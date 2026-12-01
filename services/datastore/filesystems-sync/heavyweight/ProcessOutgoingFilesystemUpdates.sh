#!/bin/sh
#: Name:        ProcessOutgoingFilesystemUpdates.sh
#: Purpose:     Detects local filesystem additions, modifications, and deletions against the shadow tree and pushes deltas to S3.
#: Author:      Peter Winter
#: Date:        30/11/2026
#: Version:     1.0
#:
#: Usage:       ProcessOutgoingFilesystemUpdates.sh "<target_directory>" "<bucket_type>"
#:              ProcessOutgoingFilesystemUpdates.sh [-h|--help]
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

machine_ip="$("${HOME}/utilities/processing/GetIP.sh")"
processing_time="$(/usr/bin/date +%s)"
shadow_dir="${target_directory}1"
sync_out_dir="${HOME}/runtime/filesystem_sync/${bucket_type}/outgoing"
exclude_file="${sync_out_dir}/exclusion_list.dat"

exclude_arg=""
if [ -f "${exclude_file}" ]
then
        exclude_arg="--exclude-from=${exclude_file}"
fi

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

# Sync additions and checksum-modified files to shadow tree and record exact paths
/usr/bin/rsync -ri --checksum ${exclude_arg} --exclude="webroot_sync_timestamp.del" "${target_directory}/" "${shadow_dir}/" \
        | /usr/bin/awk '/^>f/ { $1=""; sub(/^ /, ""); print }' \
        | while IFS= read -r rel_path
do
        if [ -n "${rel_path}" ] && [ -f "${target_directory}/${rel_path}" ]
        then
                /bin/echo "${target_directory}/${rel_path}" >> "${additions_log}"
                /bin/echo "${shadow_dir}/${rel_path}" >> "${additions_log}"
        fi
done

if [ -s "${additions_log}" ]
then
        /usr/bin/tar -czf "${additions_tar}" -T "${additions_log}" --same-owner --same-permissions
fi
/bin/rm -f "${additions_log}"

# Update deletion timestamp marker in shadow tree
/bin/rm -f "${shadow_dir}/webroot_sync_timestamp.del"
/usr/bin/date +%s > "${shadow_dir}/webroot_sync_timestamp.del"

# Detect files present in shadow tree that were removed from target_directory
/usr/bin/rsync -ri --dry-run --ignore-existing ${exclude_arg} --exclude="webroot_sync_timestamp.del" "${shadow_dir}/" "${target_directory}/" \
        | /usr/bin/awk '/^>f/ { $1=""; sub(/^ /, ""); print }' \
        | while IFS= read -r rel_path
do
        if [ -n "${rel_path}" ] && [ -f "${shadow_dir}/${rel_path}" ]
        then
                /bin/echo "${target_directory}/${rel_path}" >> "${deletions_log}"
                /bin/echo "${shadow_dir}/${rel_path}" >> "${deletions_log}"
                /bin/rm -f "${shadow_dir}/${rel_path}"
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
