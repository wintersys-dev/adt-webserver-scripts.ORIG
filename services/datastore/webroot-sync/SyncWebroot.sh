#!/bin/sh
#: Name:        SyncWebroot.sh
#: Purpose:     Two-way multi-node/multi-region webroot synchronization via rclone bisync with automatic first-boot resync and www-data ownership enforcement.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.0
#:
#: Usage:       SyncWebroot.sh "<target_directory>" "<bucket_name>"
#:              SyncWebroot.sh [-h|--help]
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

target_directory="${1%/}"
bucket_name="${2}"

if [ -z "${target_directory}" ] || [ -z "${bucket_name}" ]
then
        /bin/echo "Usage: $0 <target_directory> <bucket_name>" >&2
        exit 1
fi

datastore_ops="${HOME}/services/datastore/operations"

# Wait until initial installation has completed before syncing
if [ -z "$("${datastore_ops}/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")" ]
then
        exit 0
fi

# Prevent overlapping rclone bisync runs on this node
node_id="$(/bin/hostname)"
lock_script="${HOME}/utilities/remote/ManageTaskLock.sh"
node_lock="rclone-bisync-${node_id}-${bucket_name}"

if ! "${lock_script}" acquire "${node_lock}" 180
then
        exit 0
fi
trap '"${lock_script}" release "${node_lock}" || true' EXIT INT TERM

# Resolve first configured rclone remote name (e.g. "s3:")
rclone_remote="$(/usr/bin/rclone listremotes 2>/dev/null | /usr/bin/head -n 1)"
if [ -z "${rclone_remote}" ]
then
        /bin/echo "Error: No rclone remote configured in rclone.conf" >&2
        exit 1
fi

sync_dir="${HOME}/runtime/filesystem_sync/${bucket_name}"
exclude_file="${sync_dir}/rclone_excludes.txt"
init_marker="${sync_dir}/.bisync_initialized"
/bin/mkdir -p "${sync_dir}"

# Build clean rclone filter list excluding DIRECTORIES_TO_MOUNT and exclusion_list.dat
: > "${exclude_file}"
dirs_to_mount="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'DIRECTORIES_TO_MOUNT' 2>/dev/null | /usr/bin/tr ':' ' ' || true)"

for raw_dir in ${dirs_to_mount}
do
        [ -z "${raw_dir}" ] && continue
        rel_mount="${raw_dir#${target_directory}/}"
        rel_mount="${rel_mount#/}"
        rel_mount="${rel_mount%/}"
        [ -n "${rel_mount}" ] && /bin/echo "/${rel_mount}/**" >> "${exclude_file}"
done

if [ -f "${sync_dir}/outgoing/exclusion_list.dat" ]
then
        while IFS= read -r ex_pat
        do
                [ -z "${ex_pat}" ] && continue
                case "${ex_pat}" in \#*) continue ;; esac
                clean_pat="${ex_pat#/}"
                /bin/echo "/${clean_pat}" >> "${exclude_file}"
        done < "${sync_dir}/outgoing/exclusion_list.dat"
fi

# On first boot of a new webserver, pull authoritative S3 state into local webroot via --resync
resync_flag=""
if [ ! -f "${init_marker}" ]
then
        resync_flag="--resync-mode path2"
fi

if /usr/bin/rclone bisync "${target_directory}" "${rclone_remote}${bucket_name}" \
        --exclude-from "${exclude_file}" \
        --resilient \
        --recover \
        --conflict-resolve newer \
        --fix-case \
        --fast-list \
        --links \
        --transfers 8 \
        ${resync_flag}
then
        /bin/touch "${init_marker}"
fi

# Enforce www-data:www-data ownership across webroot (excluding mounted S3 asset directories)
/bin/chown -h www-data:www-data "${target_directory}"
for entry in "${target_directory}"/*
do
        [ -e "${entry}" ] || [ -L "${entry}" ] || continue
        skip_mount="0"
        for raw_dir in ${dirs_to_mount}
        do
                [ -z "${raw_dir}" ] && continue
                case "${raw_dir}" in
                        /*) m_path="${raw_dir%/}" ;;
                        *)  m_path="${target_directory}/${raw_dir#/}"
                            m_path="${m_path%/}" ;;
                esac
                [ "${entry}" = "${m_path}" ] && skip_mount="1" && break
        done
        [ "${skip_mount}" = "1" ] && continue
        /bin/chown -Rh www-data:www-data "${entry}"
done

exit 0
