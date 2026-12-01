#!/bin/sh
#: Name:        ProcessOutgoingFilesystemUpdates.sh
#: Purpose:     Detects local filesystem additions, modifications, symlinks, directories, and deletions via rsync state diffing and pushes deltas to S3.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.0
#:
#: Usage:       ProcessOutgoingFilesystemUpdates.sh "<target_directory>" "<bucket_type>"
#:              ProcessOutgoingFilesystemUpdates.sh [-h|--help]
###################################################################################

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

target_directory="${1%/}"
bucket_type="${2}"

if [ -z "${target_directory}" ] || [ -z "${bucket_type}" ]
then
        /bin/echo "Usage: $0 <target_directory> <bucket_type>" >&2
        exit 1
fi

machine_ip="$("${HOME}/utilities/processing/GetIP.sh")"
processing_time="$(/usr/bin/date +%s)"
shadow_dir="${target_directory}1"
sync_out_dir="${HOME}/runtime/filesystem_sync/${bucket_type}/outgoing"
exclude_file="${sync_out_dir}/exclusion_list.dat"

# Build rsync exclusions from exclusion_list.dat and DIRECTORIES_TO_MOUNT
rsync_excludes="${sync_out_dir}/.rsync_excludes.$$"
: > "${rsync_excludes}"
trap '/bin/rm -f "${rsync_excludes}"' EXIT INT TERM

if [ -f "${exclude_file}" ]
then
        /bin/cat "${exclude_file}" >> "${rsync_excludes}"
fi

dirs_to_mount="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'DIRECTORIES_TO_MOUNT' 2>/dev/null | /usr/bin/tr ':' ' ' || true)"
for raw_dir in ${dirs_to_mount}
do
        [ -z "${raw_dir}" ] && continue
        rel_mount="${raw_dir#${target_directory}/}"
        rel_mount="${rel_mount#/}"
        rel_mount="${rel_mount%/}"
        [ -n "${rel_mount}" ] && /bin/echo "/${rel_mount}/" >> "${rsync_excludes}"
done

exclude_arg="--exclude-from=${rsync_excludes}"

# On first run, initialize the shadow tree cleanly and exit
if [ ! -d "${shadow_dir}" ]
then
        /bin/mkdir -p "${shadow_dir}"
        /usr/bin/rsync -a ${exclude_arg} "${target_directory}/" "${shadow_dir}/"
        exit 0
fi

additions_log="${sync_out_dir}/additions/additions.${machine_ip}-${processing_time}-.log"
additions_tar="${sync_out_dir}/additions/additions.${machine_ip}-${processing_time}-.tar.gz"
deletions_log="${sync_out_dir}/deletions/deletions.${machine_ip}-${processing_time}-.log"

: > "${additions_log}"

# Sync new/modified files (>f), symlinks (>L), and newly created directories (cd) to shadow tree
/usr/bin/rsync -ri --checksum ${exclude_arg} --exclude="webroot_sync_timestamp.del" "${target_directory}/" "${shadow_dir}/" \

        | /usr/bin/awk '/^(>f|>L|cd)/ { $1=""; sub(/^ /, ""); print }' \
        | while IFS= read -r rel_path
do
        rel_path="${rel_path%/}"
        [ -z "${rel_path}" ] && continue
        src_item="${target_directory}/${rel_path}"
        shd_item="${shadow_dir}/${rel_path}"

        if [ -L "${src_item}" ] || [ -f "${src_item}" ] || [ -d "${src_item}" ]
        then
                /bin/echo "${src_item}" >> "${additions_log}"
                /bin/echo "${shd_item}" >> "${additions_log}"
        fi
done

if [ -s "${additions_log}" ]
then
        /usr/bin/tar --no-recursion -czf "${additions_tar}" -T "${additions_log}"
fi
/bin/rm -f "${additions_log}"

# Update deletion timestamp marker in shadow tree
/bin/rm -f "${shadow_dir}/webroot_sync_timestamp.del"
/usr/bin/date +%s > "${shadow_dir}/webroot_sync_timestamp.del"

# Detect files, symlinks, and directories present in shadow tree that were removed from target_directory
/usr/bin/rsync -ri --dry-run --ignore-existing ${exclude_arg} --exclude="webroot_sync_timestamp.del" "${shadow_dir}/" "${target_directory}/" \

        | /usr/bin/awk '/^(>f|>L|cd)/ { $1=""; sub(/^ /, ""); print }' \
        | while IFS= read -r rel_path
do
        rel_path="${rel_path%/}"
        [ -z "${rel_path}" ] && continue
        src_item="${target_directory}/${rel_path}"
        shd_item="${shadow_dir}/${rel_path}"

        if [ ! -e "${src_item}" ] && [ ! -L "${src_item}" ]
        then
                if [ -d "${shd_item}" ] && [ ! -L "${shd_item}" ]
                then
                        /bin/echo "DIR:${src_item}" >> "${deletions_log}"
                        /bin/rm -rf "${shd_item}"
                else
                        /bin/echo "${src_item}" >> "${deletions_log}"
                        /bin/rm -f "${shd_item}"
                fi
        fi
done

# Remove empty directories cleanly (excluding the root directories themselves)
/usr/bin/find "${target_directory}" -mindepth 1 -type d -empty -delete 2>/dev/null || true
/usr/bin/find "${shadow_dir}" -mindepth 1 -type d -empty -delete 2>/dev/null || true

rnd="$(/usr/bin/shuf -i1-10000 -n1)"
datastore_ops="${HOME}/services/datastore/operations"

if [ -f "${additions_tar}" ]
then
        "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${additions_tar}" "filesystem-sync/${bucket_type}/additions/" "distributed" "no" "${target_directory}"
        hist_tar="${sync_out_dir}/additions/additions.${machine_ip}-${processing_time}-${rnd}.tar.gz"
        /bin/mv "${additions_tar}" "${hist_tar}"
        "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${hist_tar}" "filesystem-sync/${bucket_type}/historical/additions/" "distributed" "no" "${target_directory}"
        /bin/rm -f "${hist_tar}"
fi

if [ -f "${deletions_log}" ] && [ -s "${deletions_log}" ]
then
        "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${deletions_log}" "filesystem-sync/${bucket_type}/deletions/" "distributed" "no" "${target_directory}"
        hist_log="${sync_out_dir}/deletions/deletions.${machine_ip}-${processing_time}-${rnd}.log"
        /bin/mv "${deletions_log}" "${hist_log}"
        "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${hist_log}" "filesystem-sync/${bucket_type}/historical/deletions/" "distributed" "no" "${target_directory}"
        /bin/rm -f "${hist_log}"
fi

exit 0
