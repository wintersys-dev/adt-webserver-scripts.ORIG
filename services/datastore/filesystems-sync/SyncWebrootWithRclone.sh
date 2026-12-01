#!/bin/sh
#: Name:        SyncWebrootWithRclone.sh
#: Purpose:     Two-way multi-node/multi-region webroot synchronization via rclone bisync using Wintersys ADT Datastore operations.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.0
#:
#: Usage:       SyncWebrootWithRclone.sh "<target_directory>" [bucket_type]
#:              SyncWebrootWithRclone.sh [-h|--help]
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
set -x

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
bucket_type="${2:-webroot-sync}"

if [ -z "${target_directory}" ]
then
        /bin/echo "Usage: $0 <target_directory> [bucket_type]" >&2
        exit 1
fi

datastore_ops="${HOME}/services/datastore/operations"
extract_val="${HOME}/utilities/config/ExtractConfigValue.sh"
lock_script="${HOME}/utilities/remote/ManageTaskLock.sh"
node_id="$(/bin/hostname)"

# Wait until initial installation has completed before syncing
if [ -z "$("${datastore_ops}/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")" ]
then
        exit 0
fi

dir_slug="$(/bin/echo "${target_directory#/}" | /usr/bin/tr '[:upper:]' '[:lower:]' | /bin/sed 's/[^a-z0-9]/-/g; s/--*/-/g; s/^-//; s/-$//')"
node_lock="rclone-bisync-${node_id}-${dir_slug}"
sync_dir="${HOME}/runtime/filesystem_sync/${dir_slug}"
applying_guard="${sync_dir}/.applying_sync"

/bin/mkdir -p "${sync_dir}"

if ! "${lock_script}" acquire "${node_lock}" 180
then
        exit 0
fi
trap '/bin/rm -f "${applying_guard}"; "${lock_script}" release "${node_lock}" || true' EXIT INT TERM

# Use Wintersys MountDatastore.sh to derive the exact globally unique bucket name and create it on S3
bucket_specifier="$(/bin/echo "${target_directory}" | /bin/sed 's:/:-:g')"
"${datastore_ops}/MountDatastore.sh" "${bucket_type}" "distributed" "${bucket_specifier}"

# Locate rclone configuration file used by Wintersys ADT
rclone_cfg=""
for candidate_cfg in "${HOME}/.config/rclone/rclone.conf" "/root/.config/rclone/rclone.conf" "${HOME}/runtime/rclone/rclone.conf"
do
        if [ -r "${candidate_cfg}" ]
        then
                rclone_cfg="${candidate_cfg}"
                break
        fi
done

rclone_cfg_arg=""
[ -n "${rclone_cfg}" ] && rclone_cfg_arg="--config ${rclone_cfg}"

rclone_remote="$(/usr/bin/rclone ${rclone_cfg_arg} listremotes 2>/dev/null | /usr/bin/head -n 1)"
if [ -z "${rclone_remote}" ]
then
        /bin/echo "Error: No rclone remote found in rclone.conf" >&2
        exit 1
fi

# Resolve the exact bucket created by MountDatastore.sh matching the target directory specifier
clean_spec="${bucket_specifier#-}"
bucket_name="$(/usr/bin/rclone ${rclone_cfg_arg} lsd "${rclone_remote}" 2>/dev/null | /usr/bin/awk '{print $NF}' | /usr/bin/grep -F "${clean_spec}" | /usr/bin/head -n 1 || true)"

if [ -z "${bucket_name}" ]
then
        /bin/echo "Error: Could not resolve Datastore bucket matching '${clean_spec}' on remote '${rclone_remote}'" >&2
        exit 1
fi

exclude_file="${sync_dir}/rclone_excludes.txt"
init_marker="${sync_dir}/.bisync_initialized"

# Build clean rclone filter list excluding DIRECTORIES_TO_MOUNT and exclusion_list.dat
: > "${exclude_file}"
dirs_to_mount="$("${extract_val}" 'DIRECTORIES_TO_MOUNT' 2>/dev/null | /usr/bin/tr ':' ' ' || true)"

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

# Auto-detect initial webserver (empty bucket -> --resync pushes local to S3) vs secondary/autoscaled node (populated bucket -> pull S3 first, then --resync)
resync_flag=""
seed_lock="rclone-seed-${dir_slug}"
seed_lock_held="0"

if [ ! -f "${init_marker}" ]
then
        if ! "${lock_script}" acquire "${seed_lock}" 120
        then
                exit 0
        fi
        seed_lock_held="1"

        bucket_has_files="$(/usr/bin/rclone ${rclone_cfg_arg} lsf "${rclone_remote}${bucket_name}" --max-depth 1 2>/dev/null | /usr/bin/head -n 1 || true)"
        if [ -n "${bucket_has_files}" ]
        then
                /usr/bin/rclone ${rclone_cfg_arg} copy "${rclone_remote}${bucket_name}" "${target_directory}" \
                        --exclude-from "${exclude_file}" \
                        --fast-list \
                        --links \
                        --transfers 8
        fi
        resync_flag="--resync"
fi

/bin/touch "${applying_guard}"

if /usr/bin/rclone ${rclone_cfg_arg} bisync "${target_directory}" "${rclone_remote}${bucket_name}" \
        --exclude-from "${exclude_file}" \
        --check-access=false \
        --force \
        --fast-list \
        --links \
        --transfers 8 \
        ${resync_flag}
then
        /bin/touch "${init_marker}"
fi

if [ "${seed_lock_held}" = "1" ]
then
        "${lock_script}" release "${seed_lock}" || true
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

/bin/rm -f "${applying_guard}"
exit 0


