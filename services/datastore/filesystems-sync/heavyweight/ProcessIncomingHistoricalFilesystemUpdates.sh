#!/bin/sh
#: Name:        ProcessIncomingHistoricalFilesystemUpdates.sh
#: Purpose:     Replays chronological historical addition, symlink, and recursive directory deletion archives on newly scaled or rebooted webservers.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     2.2
#:
#: Usage:       ProcessIncomingHistoricalFilesystemUpdates.sh "<target_directory>" "<bucket_type>"
#:              ProcessIncomingHistoricalFilesystemUpdates.sh [-h|--help]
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

target_directory="${1%/}"
bucket_type="${2}"

if [ -z "${target_directory}" ] || [ -z "${bucket_type}" ]
then
        /bin/echo "Usage: $0 <target_directory> <bucket_type>" >&2
        exit 1
fi

machine_ip="$("${HOME}/utilities/processing/GetIP.sh")"
datastore_ops="${HOME}/services/datastore/operations"
sync_base="${HOME}/runtime/filesystem_sync"
in_del_dir="${sync_base}/${bucket_type}/historical/incoming/deletions"
in_add_dir="${sync_base}/${bucket_type}/historical/incoming/additions"
audit_dir="${sync_base}/audit"

/bin/mkdir -p "${in_del_dir}/processed" "${in_add_dir}/processed" "${audit_dir}"

# Download and chronologically sort historical deletions
deletions="$("${datastore_ops}/ListFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}/historical/deletions/" "${target_directory}" | /usr/bin/awk -F'/' '{print $NF}' | /usr/bin/tr -d ' \r' | /usr/bin/sort -t'-' -k2,2n || true)"

if [ -n "${deletions}" ]
then
        for deletion in ${deletions}
        do
                if [ ! -f "${in_del_dir}/processed/${deletion}" ]
                then
                        "${datastore_ops}/GetFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}/historical/deletions/${deletion}" "${in_del_dir}" "${target_directory}"
                fi
        done

        audit_header="0"
        for archive in ${deletions}
        do
                archive_path="${in_del_dir}/${archive}"
                [ -f "${archive_path}" ] || continue

                if ! /bin/echo "${archive}" | /usr/bin/grep -Fq "${machine_ip}" && [ ! -f "${in_del_dir}/processed/${archive}" ]
                then
                        if [ "${audit_header}" = "0" ]
                        then
                                {
                                        /bin/echo "======================================================================"
                                        /bin/echo "HISTORICAL FILES REMOVED ($(/usr/bin/date))"
                                        /bin/echo "======================================================================"
                                } >> "${audit_dir}/deletions.log"
                                audit_header="1"
                        fi

                        {
                                /bin/echo ""
                                /bin/echo "Removed files from historical archive: ${archive}"
                                /bin/cat "${archive_path}"
                        } >> "${audit_dir}/deletions.log"

                        while IFS= read -r del_entry
                        do
                                [ -z "${del_entry}" ] && continue
                                case "${del_entry}" in
                                        DIR:*)
                                                del_dir="${del_entry#DIR:}"
                                                del_dir="${del_dir%/}"
                                                case "${del_dir}" in
                                                        "${target_directory}"/*)
                                                                if [ -d "${del_dir}" ] && [ ! -L "${del_dir}" ]
                                                                then
                                                                        /bin/rm -rf "${del_dir}"
                                                                fi
                                                                ;;
                                                esac
                                                ;;
                                        "${target_directory}"/*)
                                                if [ -L "${del_entry}" ] || [ -f "${del_entry}" ]
                                                then
                                                        /bin/rm -f "${del_entry}"
                                                fi
                                                ;;
                                esac
                        done < "${archive_path}"
                fi
                /bin/mv -f "${archive_path}" "${in_del_dir}/processed/${archive}"
        done

        /usr/bin/find "${target_directory}" -mindepth 1 -type d -empty -delete 2>/dev/null || true
        /usr/bin/find "${target_directory}1" -mindepth 1 -type d -empty -delete 2>/dev/null || true
fi

# Download and chronologically sort historical additions
additions="$("${datastore_ops}/ListFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}/historical/additions/" "${target_directory}" | /usr/bin/awk -F'/' '{print $NF}' | /usr/bin/tr -d ' \r' | /usr/bin/sort -t'-' -k2,2n || true)"

if [ -n "${additions}" ]
then
        for addition in ${additions}
        do
                if [ ! -f "${in_add_dir}/processed/${addition}" ]
                then
                        "${datastore_ops}/GetFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}/historical/additions/${addition}" "${in_add_dir}" "${target_directory}"
                fi
        done

        audit_header="0"
        for archive in ${additions}
        do
                archive_path="${in_add_dir}/${archive}"
                [ -f "${archive_path}" ] || continue

                if ! /bin/echo "${archive}" | /usr/bin/grep -Fq "${machine_ip}" && [ ! -f "${in_add_dir}/processed/${archive}" ]
                then
                        if [ "${audit_header}" = "0" ]
                        then
                                {
                                        /bin/echo "======================================================================"
                                        /bin/echo "HISTORICAL FILES ADDED ($(/usr/bin/date))"
                                        /bin/echo "======================================================================"
                                } >> "${audit_dir}/additions.log"
                                audit_header="1"
                        fi

                        {
                                /bin/echo ""
                                /bin/echo "Added files from historical archive: ${archive}"
                                /usr/bin/tar -tzf "${archive_path}" | /bin/sed 's:^:/:g'
                        } >> "${audit_dir}/additions.log"

                        /usr/bin/tar -xzf "${archive_path}" -C / --no-same-owner --owner=www-data --group=www-data

                        # Enforce www-data:www-data and 644/755 permissions on every extracted entry and all intermediate parent directories
                        /usr/bin/tar -tzf "${archive_path}" | while IFS= read -r rel_entry
                        do
                                rel_clean="${rel_entry#./}"
                                rel_clean="${rel_clean#/}"
                                rel_clean="${rel_clean%/}"
                                [ -z "${rel_clean}" ] && continue

                                abs_entry="/${rel_clean}"

                                if [ "${abs_entry}" = "${target_directory}" ] || [ "${abs_entry}" = "${target_directory}1" ]
                                then
                                        continue
                                fi

                                if [ -L "${abs_entry}" ]
                                then
                                        /bin/chown -h www-data:www-data "${abs_entry}"
                                elif [ -d "${abs_entry}" ]
                                then
                                        /bin/chown www-data:www-data "${abs_entry}"
                                        /bin/chmod 755 "${abs_entry}"
                                elif [ -f "${abs_entry}" ]
                                then
                                        /bin/chown www-data:www-data "${abs_entry}"
                                        /bin/chmod 644 "${abs_entry}"
                                fi

                                parent_dir="$(/usr/bin/dirname "${abs_entry}")"
                                while [ -n "${parent_dir}" ] && [ "${parent_dir}" != "/" ] && [ "${parent_dir}" != "${target_directory}" ] && [ "${parent_dir}" != "${target_directory}1" ]
                                do
                                        case "${parent_dir}" in
                                                "${target_directory}"/*|"${target_directory}1"/*)
                                                        if [ -d "${parent_dir}" ]
                                                        then
                                                                /bin/chown www-data:www-data "${parent_dir}"
                                                                /bin/chmod 755 "${parent_dir}"
                                                        fi
                                                        ;;
                                                *)
                                                        break
                                                        ;;
                                        esac
                                        parent_dir="$(/usr/bin/dirname "${parent_dir}")"
                                done
                        done
                fi
                /bin/mv -f "${archive_path}" "${in_add_dir}/processed/${archive}"
        done
fi

# Ensure shadow tree matches target_directory after historical replay
if [ -d "${target_directory}1" ]
then
        /usr/bin/rsync -a --delete "${target_directory}/" "${target_directory}1/"
fi

exit 0

