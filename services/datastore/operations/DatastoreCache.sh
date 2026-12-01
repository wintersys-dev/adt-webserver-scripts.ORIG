#!/bin/sh
#: Name:        DatastoreCache.sh
#: Purpose:     Lightweight local filesystem cache with stale-if-error resilience for the "config" datastore bucket.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.0
#:
#: Usage:       DatastoreCache.sh get <bucket_type> <key> <dest_dir> [additional_specifier]
#:              DatastoreCache.sh stale-get <bucket_type> <key> <dest_dir> [additional_specifier]
#:              DatastoreCache.sh set <bucket_type> <key> <source_file> [additional_specifier]
#:              DatastoreCache.sh list <bucket_type> <prefix> [additional_specifier]
#:              DatastoreCache.sh stale-list <bucket_type> <prefix> [additional_specifier]
#:              DatastoreCache.sh set-list <bucket_type> <prefix> <list_file> [additional_specifier]
#:              DatastoreCache.sh invalidate <bucket_type> <key> [additional_specifier]
#:              DatastoreCache.sh flush
#:              DatastoreCache.sh [-h|--help]
#:
#: Parameters:
#:   $1         [Required] Action: get | stale-get | set | list | stale-list | set-list | invalidate | flush
#:   $2         [Required] Datastore bucket type (caching activates strictly when "config")
#:   $3         [Required] Object key or prefix
#:   $4         [Optional] Destination directory (get/stale-get), local file (set/set-list), or specifier
#:   $5         [Optional] Additional bucket specifier for distributed/multi-target scoping
#:
#: Environment:
#:   HOME                Resolved automatically from /home/homedir.dat
#:   DATASTORE_NO_CACHE  Set to "1" to bypass fresh cache reads completely
#:
#: Dependencies:
#:   - /home/homedir.dat
#:   - External binaries: cat, echo, grep, cut, sed, date, stat, mkdir, cp, mv, rm, chmod, basename
#:
#: Exit Codes:
#:   0          Cache hit (fresh or stale fallback) or cache write/invalidation succeeded
#:   1          Cache miss, expired entry, non-cacheable bucket, or invalid arguments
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
        exit 1
fi

action="${1}"
cache_root="${HOME}/runtime/datastore_cache"

if [ "${action}" = "flush" ]
then
        /bin/rm -rf "${cache_root}"
        exit 0
fi

bucket_type="${2}"
key="${3}"

# Strictly cache only the "config" bucket; everything else passes straight through
if [ "${bucket_type}" != "config" ] || [ -z "${key}" ]
then
        exit 1
fi

# Determine specifier for path isolation
case "${action}" in
        get|stale-get|set|set-list)
                arg4="${4}"
                specifier="${5:-default}"
                ;;
        list|stale-list|invalidate)
                specifier="${4:-default}"
                ;;
        *)
                exit 1
                ;;
esac

safe_spec="$(/bin/echo "${specifier}" | /bin/sed 's/[^a-zA-Z0-9_.-]/_/g')"
safe_key="$(/bin/echo "${key}" | /bin/sed 's/[^a-zA-Z0-9_.-]/_/g')"
bucket_cache_dir="${cache_root}/${bucket_type}/${safe_spec}"

# Determine TTL in seconds (0 = cache permanently until explicit invalidation or flush)
get_ttl() {
        case "${1}" in
                INSTALLED_SUCCESSFULLY)
                        /bin/echo "0"
                        ;;
                *ip/*|*ips/*)
                        /bin/echo "30"
                        ;;
                ssl/*)
                        /bin/echo "3600"
                        ;;
                *)
                        /bin/echo "60"
                        ;;
        esac
}

is_fresh() {
        target_path="${1}"
        ttl_seconds="${2}"

        [ -f "${target_path}" ] || return 1
        [ "${ttl_seconds}" -eq 0 ] && return 0

        now="$(/usr/bin/date +%s)"
        mtime="$(/usr/bin/stat -c %Y "${target_path}" 2>/dev/null || /bin/echo 0)"
        age="$((now - mtime))"

        [ "${age}" -lt "${ttl_seconds}" ]
}

case "${action}" in
        get)
                [ "${DATASTORE_NO_CACHE}" = "1" ] && exit 1
                dest_dir="${arg4}"
                [ -n "${dest_dir}" ] && [ -d "${dest_dir}" ] || exit 1

                cached_file="${bucket_cache_dir}/obj_${safe_key}"
                ttl="$(get_ttl "${key}")"

                if is_fresh "${cached_file}" "${ttl}"
                then
                        target_name="$(/usr/bin/basename "${key}")"
                        /bin/cp -f "${cached_file}" "${dest_dir}/${target_name}"
                        exit 0
                fi
                exit 1
                ;;

        stale-get)
                dest_dir="${arg4}"
                [ -n "${dest_dir}" ] && [ -d "${dest_dir}" ] || exit 1

                cached_file="${bucket_cache_dir}/obj_${safe_key}"
                if [ -f "${cached_file}" ]
                then
                        target_name="$(/usr/bin/basename "${key}")"
                        /bin/cp -f "${cached_file}" "${dest_dir}/${target_name}"
                        exit 0
                fi
                exit 1
                ;;

        set)
                source_file="${arg4}"
                [ -n "${source_file}" ] && [ -f "${source_file}" ] || exit 1

                if [ ! -d "${bucket_cache_dir}" ]
                then
                        /bin/mkdir -p "${bucket_cache_dir}"
                        /bin/chmod 700 "${cache_root}" "${cache_root}/${bucket_type}" "${bucket_cache_dir}" 2>/dev/null || true
                fi

                cached_file="${bucket_cache_dir}/obj_${safe_key}"
                tmp_file="${cached_file}.tmp.$$"

                /bin/cp -f "${source_file}" "${tmp_file}"
                /bin/chmod 600 "${tmp_file}"
                /bin/mv -f "${tmp_file}" "${cached_file}"

                # Invalidate cached list entries for this bucket specifier so listings stay fresh
                /bin/rm -f "${bucket_cache_dir}"/list_* 2>/dev/null || true
                exit 0
                ;;

        list)
                [ "${DATASTORE_NO_CACHE}" = "1" ] && exit 1
                cached_list="${bucket_cache_dir}/list_${safe_key}"
                ttl="$(get_ttl "${key}")"

                if is_fresh "${cached_list}" "${ttl}"
                then
                        /bin/cat "${cached_list}"
                        exit 0
                fi
                exit 1
                ;;

        stale-list)
                cached_list="${bucket_cache_dir}/list_${safe_key}"
                if [ -f "${cached_list}" ]
                then
                        /bin/cat "${cached_list}"
                        exit 0
                fi
                exit 1
                ;;

        set-list)
                list_file="${arg4}"
                [ -n "${list_file}" ] && [ -f "${list_file}" ] || exit 1

                if [ ! -d "${bucket_cache_dir}" ]
                then
                        /bin/mkdir -p "${bucket_cache_dir}"
                        /bin/chmod 700 "${cache_root}" "${cache_root}/${bucket_type}" "${bucket_cache_dir}" 2>/dev/null || true
                fi

                cached_list="${bucket_cache_dir}/list_${safe_key}"
                tmp_file="${cached_list}.tmp.$$"

                /bin/cp -f "${list_file}" "${tmp_file}"
                /bin/chmod 600 "${tmp_file}"
                /bin/mv -f "${tmp_file}" "${cached_list}"
                exit 0
                ;;

        invalidate)
                /bin/rm -f "${bucket_cache_dir}/obj_${safe_key}" "${bucket_cache_dir}"/list_* 2>/dev/null || true
                exit 0
                ;;
esac


