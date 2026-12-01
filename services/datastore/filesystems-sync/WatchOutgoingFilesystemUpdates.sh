#!/bin/sh
#: Name:        WatchOutgoingFilesystemUpdates.sh
#: Purpose:     Pure POSIX event-driven inotifywait watcher with ISDIR recursive sync, Q_OVERFLOW recovery, and periodic state reconciliation.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     2.0
#:
#: Usage:       WatchOutgoingFilesystemUpdates.sh "<target_directory>" "<bucket_type>"
#:              WatchOutgoingFilesystemUpdates.sh [-h|--help]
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
bucket_type="${2}"

if [ -z "${target_directory}" ] || [ -z "${bucket_type}" ]
then
        /bin/echo "Usage: $0 <target_directory> <bucket_type>" >&2
        exit 1
fi

if [ ! -x /usr/bin/inotifywait ]
then
        /bin/echo "Error: /usr/bin/inotifywait not installed (apt-get install -y inotify-tools)" >&2
        exit 1
fi

machine_ip="$("${HOME}/utilities/processing/GetIP.sh")"
sync_base="${HOME}/runtime/filesystem_sync/${bucket_type}"
sync_out_dir="${sync_base}/outgoing"
exclude_file="${sync_out_dir}/exclusion_list.dat"
incoming_guard="${sync_base}/.applying_incoming"
event_queue="${sync_out_dir}/.event_queue.log"
last_event_file="${sync_out_dir}/.last_event_ts"
manifest_file="${sync_out_dir}/.state_manifest.tsv"
last_audit_file="${sync_out_dir}/.last_manifest_ts"
pid_file="${sync_base}/.watcher.pid"
datastore_ops="${HOME}/services/datastore/operations"

/bin/mkdir -p "${sync_out_dir}/additions" "${sync_out_dir}/deletions"

if [ -f "${pid_file}" ]
then
        old_pid="$(/bin/cat "${pid_file}" 2>/dev/null || true)"
        if [ -n "${old_pid}" ] && /bin/kill -0 "${old_pid}" 2>/dev/null
        then
                exit 0
        fi
fi
/bin/echo "$$" > "${pid_file}"

exclude_regex=""
append_exclude() {
        pat="${1}"
        [ -z "${pat}" ] && return 0
        if [ -n "${exclude_regex}" ]
        then
                exclude_regex="${exclude_regex}|${pat}"
        else
                exclude_regex="${pat}"
        fi
}

dirs_to_mount="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'DIRECTORIES_TO_MOUNT' 2>/dev/null | /usr/bin/tr ':' ' ' || true)"
for raw_dir in ${dirs_to_mount}
do
        [ -z "${raw_dir}" ] && continue
        case "${raw_dir}" in
                /*) full_mount_path="${raw_dir%/}" ;;
                *)  full_mount_path="${target_directory}/${raw_dir#/}"
                    full_mount_path="${full_mount_path%/}" ;;
        esac
        append_exclude "^${full_mount_path}(/|$)"
done

if [ -f "${exclude_file}" ]
then
        while IFS= read -r ex_pattern
        do
                [ -z "${ex_pattern}" ] && continue
                case "${ex_pattern}" in
                        \#*) continue ;;
                esac
                clean_ex="${ex_pattern#/}"
                clean_ex="${clean_ex%/}"
                append_exclude "^${target_directory}/${clean_ex}(/|$)"
        done < "${exclude_file}"
fi

for mnt in $(/usr/bin/awk -v root="${target_directory}/" 'index($2, root) == 1 { print $2 }' /proc/mounts)
do
        append_exclude "^${mnt}(/|$)"
done

tar_exclude_arg=""
[ -f "${exclude_file}" ] && tar_exclude_arg="--exclude-from=${exclude_file}"

build_manifest() {
        out_manifest="${1}"
        prune_expr=""
        for raw_dir in ${dirs_to_mount}
        do
                [ -z "${raw_dir}" ] && continue
                case "${raw_dir}" in
                        /*) m_path="${raw_dir%/}" ;;
                        *)  m_path="${target_directory}/${raw_dir#/}"
                            m_path="${m_path%/}" ;;
                esac
                prune_expr="${prune_expr} -path '${m_path}' -prune -o"
        done

        eval "/usr/bin/find '${target_directory}' ${prune_expr} -mindepth 1 \( -type f -o -type d -o -type l \) -printf '%p|%y|%s|%T@\n' 2>/dev/null" | /usr/bin/LC_ALL=C /usr/bin/sort > "${out_manifest}"
}

build_manifest "${manifest_file}"
/usr/bin/date +%s > "${last_audit_file}"

reconcile_manifest() {
        [ ! -f "${incoming_guard}" ] || return 0
        new_manifest="${manifest_file}.new.$$"
        build_manifest "${new_manifest}"

        if ! /usr/bin/cmp -s "${manifest_file}" "${new_manifest}"
        then
                /usr/bin/awk -F'|' 'NR==FNR { old[$1]=$0; next } !($1 in old) || old[$1] != $0 { print "CREATE|" $1 }' "${manifest_file}" "${new_manifest}" >> "${event_queue}"
                /usr/bin/awk -F'|' 'NR==FNR { cur[$1]=1; next } !($1 in cur) { if ($2 == "d") print "DELETE,ISDIR|" $1; else print "DELETE|" $1 }' "${new_manifest}" "${manifest_file}" >> "${event_queue}"
                /usr/bin/date +%s > "${last_event_file}"
        fi

        /bin/mv -f "${new_manifest}" "${manifest_file}"
        /usr/bin/date +%s > "${last_audit_file}"
}

flush_batch() {
        [ -s "${event_queue}" ] || return 0

        batch_file="${event_queue}.batch.$$"
        /bin/mv -f "${event_queue}" "${batch_file}" 2>/dev/null || return 0

        processing_time="$(/usr/bin/date +%s)"
        rnd="$(/usr/bin/shuf -i1-10000 -n1)"
        raw_additions_list="${sync_out_dir}/additions/additions.${machine_ip}-${processing_time}-.raw"
        additions_list="${sync_out_dir}/additions/additions.${machine_ip}-${processing_time}-.list"
        additions_tar="${sync_out_dir}/additions/additions.${machine_ip}-${processing_time}-.tar.gz"
        raw_deletions_log="${sync_out_dir}/deletions/deletions.${machine_ip}-${processing_time}-.raw"
        deletions_log="${sync_out_dir}/deletions/deletions.${machine_ip}-${processing_time}-.log"

        : > "${raw_additions_list}"
        : > "${raw_deletions_log}"

        /usr/bin/sort -u "${batch_file}" | while IFS='|' read -r ev_flags full_path
        do
                case "${ev_flags}" in
                        *Q_OVERFLOW*)
                                reconcile_manifest
                                continue
                                ;;
                esac

                [ -z "${full_path}" ] && continue
                case "${full_path}" in
                        "${target_directory}"/*) ;;
                        *) continue ;;
                esac

                if [ -L "${full_path}" ] || [ -f "${full_path}" ]
                then
                        /bin/echo "${full_path}" >> "${raw_additions_list}"
                elif [ -d "${full_path}" ]
                then
                        /usr/bin/find "${full_path}" \( -type f -o -type d -o -type l \) 2>/dev/null >> "${raw_additions_list}"
                elif [ ! -e "${full_path}" ]
                then
                        case "${ev_flags}" in
                                *ISDIR*) /bin/echo "DIR:${full_path}" >> "${raw_deletions_log}" ;;
                                *)       /bin/echo "${full_path}" >> "${raw_deletions_log}" ;;
                        esac
                fi
        done
        /bin/rm -f "${batch_file}"

        /usr/bin/sort -u "${raw_additions_list}" > "${additions_list}"
        /bin/sort -u "${raw_deletions_log}" > "${deletions_log}"
        /bin/rm -f "${raw_additions_list}" "${raw_deletions_log}"

        if [ -s "${additions_list}" ]
        then
                /usr/bin/tar --no-recursion -czf "${additions_tar}" ${tar_exclude_arg} -T "${additions_list}"
                "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${additions_tar}" "filesystem-sync/${bucket_type}/additions/" "distributed" "no" "${target_directory}"
                hist_tar="${sync_out_dir}/additions/additions.${machine_ip}-${processing_time}-${rnd}.tar.gz"
                /bin/mv "${additions_tar}" "${hist_tar}"
                "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${hist_tar}" "filesystem-sync/${bucket_type}/historical/additions/" "distributed" "no" "${target_directory}"
                /bin/rm -f "${hist_tar}"
        fi
        /bin/rm -f "${additions_list}"

        if [ -s "${deletions_log}" ]
        then
                "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${deletions_log}" "filesystem-sync/${bucket_type}/deletions/" "distributed" "no" "${target_directory}"
                hist_log="${sync_out_dir}/deletions/deletions.${machine_ip}-${processing_time}-${rnd}.log"
                /bin/mv "${deletions_log}" "${hist_log}"
                "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${hist_log}" "filesystem-sync/${bucket_type}/historical/deletions/" "distributed" "no" "${target_directory}"
                /bin/rm -f "${hist_log}"
        else
                /bin/rm -f "${deletions_log}"
        fi

        build_manifest "${manifest_file}"
}

(
        while true
        do
                /bin/sleep 1
                now_ts="$(/usr/bin/date +%s)"

                if [ -s "${event_queue}" ] && [ -f "${last_event_file}" ]
                then
                        last_ts="$(/bin/cat "${last_event_file}" 2>/dev/null || /bin/echo "${now_ts}")"
                        if [ "$((now_ts - last_ts))" -ge 2 ]
                        then
                                flush_batch
                        fi
                elif [ -f "${last_audit_file}" ]
                then
                        last_audit="$(/bin/cat "${last_audit_file}" 2>/dev/null || /bin/echo "${now_ts}")"
                        if [ "$((now_ts - last_audit))" -ge 900 ]
                        then
                                reconcile_manifest
                        fi
                fi
        done
) &
flusher_pid="$!"

trap '/bin/kill "${flusher_pid}" 2>/dev/null || true; /bin/rm -f "${pid_file}" "${event_queue}" "${last_event_file}"' EXIT INT TERM

if [ -n "${exclude_regex}" ]
then
        /usr/bin/inotifywait -m -r -q --exclude "${exclude_regex}" \
                -e create -e close_write -e moved_to -e moved_from -e delete \
                --format '%e|%w%f' "${target_directory}"
else
        /usr/bin/inotifywait -m -r -q \
                -e create -e close_write -e moved_to -e moved_from -e delete \
                --format '%e|%w%f' "${target_directory}"
fi | while IFS= read -r raw_event
do
        if [ ! -f "${incoming_guard}" ]
        then
                /bin/echo "${raw_event}" >> "${event_queue}"
                /usr/bin/date +%s > "${last_event_file}"
        fi
done



