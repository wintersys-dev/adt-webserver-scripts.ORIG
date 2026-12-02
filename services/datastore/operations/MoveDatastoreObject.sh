#!/bin/sh
#: Name:        MoveDatastoreObject.sh
#: Purpose:     Context-aware S3 datastore native object relocation and renaming utility.
#: Author:      Peter Winter
#: Date:        02/12/2026
#: Version:     1.0
#:
#: Usage:       MoveDatastoreObject.sh <bucket_type> <original_object> <new_object> <mode> [additional_specifier]
#:              MoveDatastoreObject.sh [-h|--help]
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
set -e

if [ "${1}" = "-h" ] || [ "${1}" = "--help" ]
then
        /usr/bin/grep '^#:' "$0" | /usr/bin/cut -c 4-
        exit 0
fi

if [ -r /home/homedir.dat ]
then
        HOME="$(/bin/cat /home/homedir.dat)"
else
        /bin/echo "Error: Application root configuration file missing at /home/homedir.dat" >&2
        exit 1
fi

if [ ! -d "${HOME}/runtime/logs/datastore" ]
then
        /bin/mkdir -p "${HOME}/runtime/logs/datastore"
fi

LOG_FILE="${HOME}/runtime/logs/datastore/MoveDatastoreObject.log"

log_error()
{
        error_msg="[$(/bin/date '+%Y-%m-%d %H:%M:%S')] ERROR: ${1}"
        /bin/echo "${error_msg}" >&2
        if [ -w "${LOG_FILE}" ] || [ -w "$(/usr/bin/dirname "${LOG_FILE}")" ]
        then
                /bin/echo "${error_msg}" >> "${LOG_FILE}"
        fi
}

if [ -z "${1}" ] || [ -z "${2}" ] || [ -z "${3}" ] || [ -z "${4}" ]
then
        log_error "4 arguments are required and 1 optional argument"
        /bin/echo "Usage: $0 <bucket_type> <original_object> <new_object> <mode> [additional_specifier]" >&2
        exit 1
fi

bucket_type="${1}"
original_object="${2}"
new_object="${3}"
mode="${4}"
additional_specifier="${5}"

resolver_script="${HOME}/services/datastore/operations/ResolveBucketName.sh"
if [ ! -f "${resolver_script}" ] || [ ! -x "${resolver_script}" ]
then
        /bin/echo "Error: Bucket resolver script missing or not executable at ${resolver_script}" >&2
        exit 1
fi

active_bucket="$("${resolver_script}" "${bucket_type}" "${additional_specifier}")"

DATASTORE_TOOL="$("${HOME}/utilities/config/ExtractBuildStyleValues.sh" "DATASTORETOOL" | /usr/bin/awk -F':' '{print $2}')"
S3_ACCESS_KEY="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'S3ACCESSKEY')"

no_tokens="$(/bin/echo "${S3_ACCESS_KEY}" | /usr/bin/fgrep -o '|' | /usr/bin/wc -l)"
no_tokens="$(/usr/bin/expr "${no_tokens}" + 1)"

count="1"
execution_driver="${HOME}/services/datastore/operations/${DATASTORE_TOOL}/PerformMoveDatastoreObject.sh"

if [ "${mode}" = "local" ]
then
        "${execution_driver}" "${active_bucket}/${original_object}" "${active_bucket}/${new_object}" "${count}"
elif [ "${mode}" = "distributed" ]
then
        pids=""
        failed="0"
        while [ "${count}" -le "${no_tokens}" ]
        do
                "${execution_driver}" "${active_bucket}/${original_object}" "${active_bucket}/${new_object}" "${count}" &
                pids="${pids} $!"
                count="$(/usr/bin/expr "${count}" + 1)"
        done
        for pid in ${pids}
        do
                if ! wait "${pid}"
                then
                        failed="1"
                fi
        done
        if [ "${failed}" = "1" ]
        then
                log_error "One or more distributed move workers failed for ${active_bucket}/${original_object}"
                exit 1
        fi
else
        log_error "Invalid routine mode '${mode}'. Must be 'local' or 'distributed'."
        exit 1
fi

exit 0

