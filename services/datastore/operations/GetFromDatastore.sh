#!/bin/sh
#: Name:        GetFromDatastore.sh
#: Purpose:     Context-aware S3 datastore object retrieval and single-node fetching utility.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.0
#:
#: Usage:       GetFromDatastore.sh <bucket_type> <file_to_get> <destination> [additional_specifier]
#:              GetFromDatastore.sh [-h|--help]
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

LOG_FILE="${HOME}/runtime/logs/datastore/GetFromDatastore.log"

log_error()
{
        error_msg="[$(/bin/date '+%Y-%m-%d %H:%M:%S')] ERROR: ${1}"
        /bin/echo "${error_msg}" >&2
        
        if [ -w "${LOG_FILE}" ] || [ -w "$(/usr/bin/dirname "${LOG_FILE}")" ]
        then
                /bin/echo "${error_msg}" >> "${LOG_FILE}"
        fi
}

if [ -z "${1}" ] || [ -z "${2}" ] || [ -z "${3}" ]
then
        log_error "3 arguments are required and 1 optional argument"
        /bin/echo "Usage: $0 <bucket_type> <file_to_get> <destination> [additional_specifier]" >&2
        exit 1
fi

bucket_type="${1}"
file_to_get="${2}"
destination="${3}"
additional_specifier="${4}"

if [ -z "${destination}" ]
then
        destination="."
fi

cache_script="${HOME}/services/datastore/operations/DatastoreCache.sh"

# Serve fresh cached object immediately if available
if [ -x "${cache_script}" ] && [ -d "${destination}" ]
then
        if "${cache_script}" get "${bucket_type}" "${file_to_get}" "${destination}" "${additional_specifier}"
        then
                exit 0
        fi
fi

resolver_script="${HOME}/services/datastore/operations/ResolveBucketName.sh"
if [ ! -f "${resolver_script}" ] || [ ! -x "${resolver_script}" ]
then
        /bin/echo "Error: Bucket resolver script missing or not executable at ${resolver_script}" >&2
        exit 1
fi

active_bucket="$("${resolver_script}" "${bucket_type}" "${additional_specifier}")"
DATASTORE_TOOL="$("${HOME}/utilities/config/ExtractBuildStyleValues.sh" "DATASTORETOOL" | /usr/bin/awk -F':' '{print $2}')"
execution_driver="${HOME}/services/datastore/operations/${DATASTORE_TOOL}/PerformGetFromDatastore.sh"

if ! "${execution_driver}" "${active_bucket}/${file_to_get}" "${destination}"
then
        # Stale-if-error fallback: serve expired cached copy if S3 is temporarily unreachable
        if [ -x "${cache_script}" ] && [ -d "${destination}" ]
        then
                if "${cache_script}" stale-get "${bucket_type}" "${file_to_get}" "${destination}" "${additional_specifier}"
                then
                        exit 0
                fi
        fi
        log_error "PerformGetFromDatastore.sh driver execution failed returned an error code"
        exit 1
fi

# Update local cache after successful S3 download
if [ -x "${cache_script}" ]
then
        if [ -d "${destination}" ]
        then
                fetched_file="${destination}/$(/usr/bin/basename "${file_to_get}")"
        else
                fetched_file="${destination}"
        fi
        "${cache_script}" set "${bucket_type}" "${file_to_get}" "${fetched_file}" "${additional_specifier}" || true
fi

exit 0

