#!/bin/sh
#: Name:        SyncWebrootWithRclone.sh
#: Purpose:     Two-way multi-node/multi-region webroot synchronization via rclone bisync with automatic initial-node seeding and www-data ownership.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.2
#:
#: Usage:       SyncWebrootWithRclone.sh "<target_directory>"
#:              SyncWebrootWithRclone.sh [-h|--help]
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

target_directory="${1%/}"
if [ -z "${target_directory}" ]
then
        /bin/echo "Usage: $0 <target_directory>" >&2
        exit 1
fi

datastore_ops="${HOME}/services/datastore/operations"
extract_val="${HOME}/utilities/config/ExtractConfigValue.sh"

# Wait until initial installation has completed before syncing
if [ -z "$("${datastore_ops}/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")" ]
then
        exit 0
fi

# Build unique S3-safe bucket name from WEBSITE_URL and target_directory
website_url="$("${extract_val}" 'WEBSITE_URL' 2>/dev/null | /usr/bin/tr '[:upper:]' '[:lower:]' | /bin/sed 's/[^a-z0-9]/-/g; s/--*/-/g; s/^-//; s/-$//')"
dir_slug="$(/bin/echo "${target_directory#/}" | /usr/bin/tr '[:upper:]' '[:lower:]' | /bin/sed 's/[^a-z0-9]/-/g; s/--*/-/g; s/^-//; s/-$//')"

if [ -z "${website_url}" ] || [ -z "${dir_slug}" ]
then
        /bin/echo "Error: Unable to derive unique sync bucket name from WEBSITE_URL ('${website_url}') and target_directory ('${target_directory}')" >&2
        exit 1
fi

bucket_name="${website_url}-${dir_slug}-sync"

# Prevent overlapping rclone bisync runs on this node
node_id="$(/bin/hostname)"
lock_script="${HOME}/utilities/remote/ManageTaskLock.sh"
node_lock="rclone-bisync-${node_id}-${dir_slug}"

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

sync_dir="${HOME}/runtime/filesystem_sync/${dir_slug}"
exclude_file="${sync_dir}/rclone_excludes.txt"
init_marker="${sync_dir}/.bisync_initialized"
/bin/mkdir -p "${sync_dir}"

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

/usr/bin/rclone mkdir "${rclone_remote}${bucket_name}" >/dev/null 2>&1 || true

# Auto-detect initial webserver (empty bucket -> path1 seed) vs subsequent/autoscaled node (populated bucket -> path2 pull)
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

        bucket_has_files="$(/usr/bin/rclone lsf "${rclone_remote}${bucket_name}" --max-depth 1 2>/dev/null | /usr/bin/head -n 1 || true)"
        if [ -z "${bucket_has_files}" ]
        then
                resync_flag="--resync-mode path1"
        else
                resync_flag="--resync-mode path2"
        fi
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

exit 0

