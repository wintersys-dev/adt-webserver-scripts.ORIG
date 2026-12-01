#!/bin/sh
#: Name:        DeleteHistoricalAdditions.sh
#: Purpose:     Purges historical delta archives created at or before the backup snapshot timestamp.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.0
#:
#: Usage:       DeleteHistoricalAdditions.sh "<target_directory>" "<bucket_type>" "[backup_start_epoch]"
#:              DeleteHistoricalAdditions.sh [-h|--help]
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
cutoff_epoch="${3:-$(/usr/bin/date +%s)}"

if [ -z "${target_directory}" ] || [ -z "${bucket_type}" ]
then
        /bin/echo "Usage: $0 <target_directory> <bucket_type> [backup_start_epoch]" >&2
        exit 1
fi

datastore_ops="${HOME}/services/datastore/operations"

historical_additions="$("${datastore_ops}/ListFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}/historical/additions/" "${target_directory}" | /usr/bin/awk -F'/' '{print $NF}' | /usr/bin/tr -d ' \r' || true)"

for addition in ${historical_additions}
do
        processing_time="$(/bin/echo "${addition}" | /usr/bin/awk -F'-' '{print $2}')"

        case "${processing_time}" in
                ''|*[!0-9]*)
                        continue
                        ;;
        esac

        if [ "${processing_time}" -le "${cutoff_epoch}" ]
        then
                "${datastore_ops}/DeleteFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}/historical/additions/${addition}" "distributed" "${target_directory}"
        fi
done

historical_deletions="$("${datastore_ops}/ListFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}/historical/deletions/" "${target_directory}" | /usr/bin/awk -F'/' '{print $NF}' | /usr/bin/tr -d ' \r' || true)"

for deletion in ${historical_deletions}
do
        processing_time="$(/bin/echo "${deletion}" | /usr/bin/awk -F'-' '{print $2}')"

        case "${processing_time}" in
                ''|*[!0-9]*)
                        continue
                        ;;
        esac

        if [ "${processing_time}" -le "${cutoff_epoch}" ]
        then
                "${datastore_ops}/DeleteFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}/historical/deletions/${deletion}" "distributed" "${target_directory}"
        fi
done

exit 0


