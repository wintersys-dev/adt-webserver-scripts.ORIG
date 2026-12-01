#!/bin/sh
#: Name:        WatchWebrootWithRclone.sh
#: Purpose:     Lightweight inotifywait trigger that invokes SyncWebrootWithRclone.sh 2 seconds after local webroot changes.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.2
#:
#: Usage:       WatchWebrootWithRclone.sh "<target_directory>" [bucket_type]
###################################################################################

if [ -r /home/homedir.dat ]
then
        HOME="$(/bin/cat /home/homedir.dat)"
        export HOME
else
        exit 1
fi

target_directory="${1%/}"
bucket_type="${2:-webroot-sync}"
[ -z "${target_directory}" ] && exit 1

dir_slug="$(/bin/echo "${target_directory#/}" | /usr/bin/tr '[:upper:]' '[:lower:]' | /bin/sed 's/[^a-z0-9]/-/g; s/--*/-/g; s/^-//; s/-$//')"
sync_dir="${HOME}/runtime/filesystem_sync/${dir_slug}"
pid_file="${sync_dir}/.rclone_watcher.pid"
last_event_file="${sync_dir}/.last_rclone_event"
applying_guard="${sync_dir}/.applying_sync"
/bin/mkdir -p "${sync_dir}"

if [ -f "${pid_file}" ]
then
        old_pid="$(/bin/cat "${pid_file}" 2>/dev/null || true)"
        [ -n "${old_pid}" ] && /bin/kill -0 "${old_pid}" 2>/dev/null && exit 0
fi
/bin/echo "$$" > "${pid_file}"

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

(
        while true
        do
                /bin/sleep 1
                if [ -f "${last_event_file}" ] && [ ! -f "${applying_guard}" ]
                then
                        now_ts="$(/usr/bin/date +%s)"
                        last_ts="$(/bin/cat "${last_event_file}" 2>/dev/null || /bin/echo "${now_ts}")"
                        if [ "$((now_ts - last_ts))" -ge 2 ]
                        then
                                /bin/rm -f "${last_event_file}"
                                "${HOME}/services/datastore/filesystems-sync/SyncWebrootWithRclone.sh" "${target_directory}" "${bucket_type}" >/dev/null 2>&1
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
        if [ ! -f "${applying_guard}" ]
        then
                /bin/date +%s > "${last_event_file}"
        fi
done

