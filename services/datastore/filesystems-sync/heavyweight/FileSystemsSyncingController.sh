#!/bin/sh
#: Name:        FilesystemsSyncingController.sh
#: Purpose:     Orchestrates historical recovery, mount-gated inotifywait watcher supervision, incoming delta syncs, and S3 housekeeping.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.0
#:
#: Usage:       FilesystemsSyncingController.sh "<target_directory>" "<bucket_type>"
#:              FilesystemsSyncingController.sh [-h|--help]
#:
#: Parameters:
#:   $1         [Required] Target filesystem directory (e.g. /var/www/html)
#:   $2         [Required] Datastore bucket type (e.g. webroot-sync)
#:
#: Environment:
#:   HOME       Resolved automatically from /home/homedir.dat
#:
#: Dependencies:
#:   - /home/homedir.dat
#:   - ${HOME}/utilities/remote/ManageTaskLock.sh
#:   - ${HOME}/services/datastore/config/wrapper/ListFromDatastore.sh
#:   - ${HOME}/services/datastore/operations/MountDatastore.sh
#:   - ${HOME}/services/datastore/filesystems-sync/heavyweight/ProcessIncomingHistoricalFilesystemUpdates.sh
#:   - ${HOME}/services/datastore/filesystems-sync/heavyweight/WatchOutgoingFilesystemUpdates.sh
#:   - ${HOME}/services/datastore/filesystems-sync/heavyweight/ProcessIncomingFilesystemUpdates.sh
#:   - ${HOME}/services/datastore/filesystems-sync/heavyweight/HousekeepAdditionsSyncing.sh
#:   - ${HOME}/services/datastore/filesystems-sync/heavyweight/HousekeepDeletionsSyncing.sh
#:   - External binaries: cat, echo, grep, cut, sed, awk, date, mkdir, rm, touch, hostname, kill, nohup
#:
#: Exit Codes:
#:   0          Sync cycle completed cleanly or skipped safely due to active lock/uninstalled state
#:   1          Missing arguments or missing toolkit root configuration
###################################################################################
# License Agreement:
# This file is part of The Wintersys Agile Deployment Toolkit.
# The Agile Deployment Toolkit is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
# The Agile Deployment Toolkit is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
# You should have received a copy of the GNU General Public License
# along with The Agile Deployment Toolkit.  If not, see <http://gnu.org>.
####################################################################################

#set -x

if [ "${1}" = "-h" ] || [ "${1}" = "--help" ]
then
        /usr/bin/grep '^#:' "$0" | /usr/bin/cut -c 4-
        exit 0
fi

if [ -r /home/homedir.dat ]
then
        HOME="$(/bin/cat /home/homedir.dat)"
        export HOME
else
        /bin/echo "Error: Application root configuration file missing at /home/homedir.dat" >&2
        exit 1
fi

target_directory="${1}"
bucket_type="${2}"

if [ -z "${target_directory}" ] || [ -z "${bucket_type}" ]
then
        /bin/echo "Usage: $0 <target_directory> <bucket_type>" >&2
        exit 1
fi

if [ -z "$("${HOME}/services/datastore/config/wrapper/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")" ]
then
        exit 0
fi

sync_base="${HOME}/runtime/filesystem_sync"
sync_dir="${sync_base}/${bucket_type}"
heavyweight_dir="${HOME}/services/datastore/filesystems-sync/heavyweight"
lock_script="${HOME}/utilities/remote/ManageTaskLock.sh"
node_id="$(/bin/hostname)"


# Ensure kernel inotify limits support large webroots and bulk CMS GUI updates
if [ ! -f /etc/sysctl.d/99-wintersys-inotify.conf ]
then
        {
                /bin/echo "fs.inotify.max_user_watches=524288"
                /bin/echo "fs.inotify.max_user_queued_events=65536"
        } > /etc/sysctl.d/99-wintersys-inotify.conf
        /sbin/sysctl -p /etc/sysctl.d/99-wintersys-inotify.conf >/dev/null 2>&1 || true
fi

# Ensure all runtime working and audit directories exist
for dir in \
        "${sync_dir}/outgoing/additions" \
        "${sync_dir}/outgoing/deletions" \
        "${sync_dir}/incoming/additions/processed" \
        "${sync_dir}/incoming/deletions/processed" \
        "${sync_dir}/historical/incoming/additions/processed" \
        "${sync_dir}/historical/incoming/deletions/processed" \
        "${sync_base}/audit"
do
        if [ ! -d "${dir}" ]
        then
                /bin/mkdir -p "${dir}"
        fi
done

# Acquire per-node local mutex so incoming/historical syncs never overlap on this host
node_lock="fs-sync-node-${node_id}-${bucket_type}"
node_lock_held="0"

cleanup_node_lock() {
        rc=$?
        if [ "${node_lock_held}" = "1" ]
        then
                "${lock_script}" release "${node_lock}" || true
        fi
        exit "${rc}"
}
trap cleanup_node_lock EXIT INT TERM

if ! "${lock_script}" acquire "${node_lock}" 180
then
        exit 0
fi
node_lock_held="1"

# Determine whether historical recovery is needed (first boot or offline > 60s)
historical="0"
prev_marker="$(/bin/ls "${sync_base}"/PREVIOUSEXECUTIONTIME:* 2>/dev/null | /usr/bin/head -n 1 || true)"

if [ -z "${prev_marker}" ]
then
        historical="1"
else
        previous="$(/bin/echo "${prev_marker}" | /usr/bin/awk -F':' '{print $NF}')"
        current="$(/usr/bin/date +%s)"
        time_since_last_run="$((current - previous))"

        if [ "${time_since_last_run}" -gt 60 ]
        then
                historical="1"
        fi
        /bin/rm -f "${sync_base}"/PREVIOUSEXECUTIONTIME:*
fi

/bin/touch "${sync_base}/PREVIOUSEXECUTIONTIME:$(/usr/bin/date +%s)"

bucket_specifier="$(/bin/echo "${target_directory}" | /bin/sed 's:/:-:g')"
"${HOME}/services/datastore/operations/MountDatastore.sh" "${bucket_type}" "distributed" "${bucket_specifier}"

# Replay historical updates first if needed before starting outgoing watcher
if [ "${historical}" = "1" ]
then
        "${heavyweight_dir}/ProcessIncomingHistoricalFilesystemUpdates.sh" "${target_directory}" "${bucket_type}"
fi

# Verify all configured DIRECTORIES_TO_MOUNT under target_directory are mounted before starting watcher
mounts_ready="1"
dirs_to_mount="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'DIRECTORIES_TO_MOUNT' 2>/dev/null | /usr/bin/tr ':' ' ' || true)"

for raw_dir in ${dirs_to_mount}
do
        [ -z "${raw_dir}" ] && continue
        case "${raw_dir}" in
                /*) full_mount_path="${raw_dir%/}" ;;
                *)  full_mount_path="${target_directory}/${raw_dir#/}"
                    full_mount_path="${full_mount_path%/}" ;;
        esac

        case "${full_mount_path}" in
                "${target_directory}"/*)
                        if ! /usr/bin/awk -v m="${full_mount_path}" '$2 == m { found=1 } END { exit !found }' /proc/mounts
                        then
                                mounts_ready="0"
                                break
                        fi
                        ;;
        esac
done

if [ "${mounts_ready}" = "1" ]
then
        watcher_pid_file="${sync_dir}/.watcher.pid"
        watcher_alive="0"

        if [ -f "${watcher_pid_file}" ]
        then
                watcher_pid="$(/bin/cat "${watcher_pid_file}" 2>/dev/null || true)"
                if [ -n "${watcher_pid}" ] && /bin/kill -0 "${watcher_pid}" 2>/dev/null
                then
                        watcher_alive="1"
                fi
        fi

        if [ "${watcher_alive}" = "0" ]
        then
                /usr/bin/nohup "${heavyweight_dir}/WatchOutgoingFilesystemUpdates.sh" "${target_directory}" "${bucket_type}" >/dev/null 2>&1 &
        fi
fi

if [ "${historical}" = "0" ]
then
        "${heavyweight_dir}/ProcessIncomingFilesystemUpdates.sh" "${target_directory}" "${bucket_type}"
fi

# Run S3 delta housekeeping under a cluster-wide mutex so only one node deletes expired archives
housekeep_lock="fs-sync-housekeep-${bucket_type}"
if "${lock_script}" acquire "${housekeep_lock}" 120
then
        "${heavyweight_dir}/HousekeepAdditionsSyncing.sh" "${target_directory}" "${bucket_type}" || true
        "${heavyweight_dir}/HousekeepDeletionsSyncing.sh" "${target_directory}" "${bucket_type}" || true
        "${lock_script}" release "${housekeep_lock}" || true
fi

exit 0

