#!/bin/sh
#: Name:        FilesystemsSyncingController.sh
#: Purpose:     Orchestrates historical recovery, synchronous rsync outgoing deltas, incoming delta syncs, and S3 housekeeping.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     3.0
#:
#: Usage:       FilesystemsSyncingController.sh "<target_directory>" "<bucket_type>"
###################################################################################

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

datastore_ops="${HOME}/services/datastore/operations"

if [ -z "$("${datastore_ops}/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")" ]
then
        exit 0
fi

sync_base="${HOME}/runtime/filesystem_sync"
sync_dir="${sync_base}/${bucket_type}"
filesync_dir="${HOME}/services/datastore/filesystems-sync"
lock_script="${HOME}/utilities/remote/ManageTaskLock.sh"
node_id="$(/bin/hostname)"

for dir in \
        "${sync_dir}/outgoing/additions" \
        "${sync_dir}/outgoing/deletions" \
        "${sync_dir}/incoming/additions/processed" \
        "${sync_dir}/incoming/deletions/processed" \
        "${sync_dir}/historical/incoming/additions/processed" \
        "${sync_dir}/historical/incoming/deletions/processed" \
        "${sync_base}/audit"
do
        [ -d "${dir}" ] || /bin/mkdir -p "${dir}"
done

node_lock="fs-sync-node-${node_id}-${bucket_type}"
node_lock_held="0"

cleanup_node_lock() {
        rc=$?
        [ "${node_lock_held}" = "1" ] && "${lock_script}" release "${node_lock}" || true
        exit "${rc}"
}
trap cleanup_node_lock EXIT INT TERM

if ! "${lock_script}" acquire "${node_lock}" 180
then
        exit 0
fi
node_lock_held="1"

historical="0"
prev_marker="$(/bin/ls "${sync_base}"/PREVIOUSEXECUTIONTIME:* 2>/dev/null | /usr/bin/head -n 1 || true)"

if [ -z "${prev_marker}" ]
then
        historical="1"
else
        previous="$(/bin/echo "${prev_marker}" | /usr/bin/awk -F':' '{print $NF}')"
        current="$(/usr/bin/date +%s)"
        [ "$((current - previous))" -gt 60 ] && historical="1"
        /bin/rm -f "${sync_base}"/PREVIOUSEXECUTIONTIME:*
fi

/bin/touch "${sync_base}/PREVIOUSEXECUTIONTIME:$(/usr/bin/date +%s)"

bucket_specifier="$(/bin/echo "${target_directory}" | /bin/sed 's:/:-:g')"
"${datastore_ops}/MountDatastore.sh" "${bucket_type}" "distributed" "${bucket_specifier}"

if [ "${historical}" = "1" ]
then
        "${filesync_dir}/ProcessIncomingHistoricalFilesystemUpdates.sh" "${target_directory}" "${bucket_type}"
fi

# Verify all configured DIRECTORIES_TO_MOUNT under target_directory are mounted before running outgoing rsync diff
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
        "${filesync_dir}/ProcessOutgoingFilesystemUpdates.sh" "${target_directory}" "${bucket_type}"
fi

if [ "${historical}" = "0" ]
then
        "${filesync_dir}/ProcessIncomingFilesystemUpdates.sh" "${target_directory}" "${bucket_type}"
fi

housekeep_lock="fs-sync-housekeep-${bucket_type}"
if "${lock_script}" acquire "${housekeep_lock}" 120
then
        "${filesync_dir}/HousekeepAdditionsSyncing.sh" "${target_directory}" "${bucket_type}" || true
        "${filesync_dir}/HousekeepDeletionsSyncing.sh" "${target_directory}" "${bucket_type}" || true
        "${lock_script}" release "${housekeep_lock}" || true
fi

exit 0
