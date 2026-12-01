#!/bin/sh
#: Name:        WatchWebroot.sh
#: Purpose:     Lightweight inotifywait trigger that invokes SyncWebrootWithRclone.sh 2 seconds after local webroot changes.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.0
#:
#: Usage:       WatchWebroot.sh "<target_directory>" "<bucket_name>"
###################################################################################

if [ -r /home/homedir.dat ]
then
        HOME="$(/bin/cat /home/homedir.dat)"
        export HOME
else
        exit 1
fi

target_directory="${1%/}"
bucket_name="${2}"
[ -z "${target_directory}" ] || [ -z "${bucket_name}" ] && exit 1

sync_dir="${HOME}/runtime/filesystem_sync/${bucket_name}"
pid_file="${sync_dir}/.rclone_watcher.pid"
last_event_file="${sync_dir}/.last_rclone_event"
/bin/mkdir -p "${sync_dir}"

# Ensure single watcher instance
if [ -f "${pid_file}" ]
then
        old_pid="$(/bin/cat "${pid_file}" 2>/dev/null || true)"
        [ -n "${old_pid}" ] && /bin/kill -0 "${old_pid}" 2>/dev/null && exit 0
fi
/bin/echo "$$" > "${pid_file}"

# Exclude DIRECTORIES_TO_MOUNT so S3 asset mounts never trigger bisync loops
exclude_regex=""
dirs_to_mount="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'DIRECTORIES_TO_MOUNT' 2>/dev/null | /usr/bin/tr ':' ' ' || true)"
for raw_dir in ${dirs_to_mount}
do
        [ -z "${raw_dir}" ] && continue
        case "${raw_dir}" in
                /*) m_path="${raw_dir%/}" ;;
                *)  m_path="${target_directory}/${raw_dir#/}"
                    m_path="${m_path%/}" ;;
        esac
        exclude_regex="${exclude_regex:+${exclude_regex}|}^${m_path}(/|$)"
done

# 2-second quiet debounce trigger
(
        while true
        do
                /bin/sleep 1
                if [ -f "${last_event_file}" ]
                then
                        now_ts="$(/usr/bin/date +%s)"
                        last_ts="$(/bin/cat "${last_event_file}" 2>/dev/null || /bin/echo "${now_ts}")"
                        if [ "$((now_ts - last_ts))" -ge 2 ]
                        then
                                /bin/rm -f "${last_event_file}"
                                "${HOME}/services/datastore/filesystems-sync/SyncWebrootWithRclone.sh" "${target_directory}" "${bucket_name}" >/dev/null 2>&1
                        fi
                fi
        done
) &
debouncer_pid="$!"
trap '/bin/kill "${debouncer_pid}" 2>/dev/null || true; /bin/rm -f "${pid_file}" "${last_event_file}"' EXIT INT TERM

if [ -n "${exclude_regex}" ]
then
        /usr/bin/inotifywait -m -r -q --exclude "${exclude_regex}" -e create -e close_write -e moved_to -e moved_from -e delete "${target_directory}"
else
        /usr/bin/inotifywait -m -r -q -e create -e close_write -e moved_to -e moved_from -e delete "${target_directory}"
fi | while IFS= read -r _ignored_event
do
        /usr/bin/date +%s > "${last_event_file}"
done
