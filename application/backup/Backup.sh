#!/bin/sh
#: Name:        Backup.sh
#: Purpose:     Synchronizes the active webroot, embeds the sync delta cursor,
#:              strips excluded paths, archives it, and uploads to the datastore.
#: Author:      Peter Winter
#: Date:        02/12/2026
#: Version:     1.0
#:
#: Usage:       Backup.sh "<periodicity>" ["build-machine"|"none"] [max_archives]
#:              Backup.sh [-h|--help]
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

# Exit immediately if any command exits with a non-zero status
set -e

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
        /bin/echo "Application root configuration file missing at /home/homedir.dat" >&2
        exit 1
fi

if [ -z "${1}" ]
then
        /bin/echo "Error: This script needs to be run with the <build periodicity> parameter." >&2
        /bin/echo "Usage: $0 <hourly|daily|weekly|monthly|bimonthly|shutdown|manual> [build-machine|none] [max_archives]" >&2
        exit 1
fi

if [ -z "$("${HOME}/services/datastore/config/wrapper/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")" ]
then
        exit 0
fi

if [ ! -f "${HOME}/runtime/WEBSERVER_READY" ]
then
        exit 0
fi

machine_ip="$("${HOME}/utilities/processing/GetIP.sh")"

log_dir="${HOME}/logs/backup"
if [ ! -d "${log_dir}" ]
then
        /bin/mkdir -p "${log_dir}"
fi

timestamp="$(/bin/date +%Y%m%d%H%M%S)"
log_file="backup_out_${timestamp}"
err_file="backup_err_${timestamp}"

/bin/echo "Log file is at: ${log_dir}/${log_file} on machine with ip address ${machine_ip}"
/bin/echo "Error file is at: ${log_dir}/${err_file} on machine with ip address ${machine_ip}"

exec 1>>"${log_dir}/${log_file}"
exec 2>>"${log_dir}/${err_file}"

WEBSITE_URL="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'WEBSITEURL')"
WEBSITE_NAME="$(/bin/echo "${WEBSITE_URL}" | /usr/bin/awk -F'.' '{print $2}')"
WEBSITE_SUBDOMAIN="$(/bin/echo "${WEBSITE_URL}" | /usr/bin/awk -F'.' '{print $1}')"
ROOT_DOMAIN="$(/bin/echo "${WEBSITE_URL}" | /usr/bin/awk -F'.' '{$1=""}1' | /bin/sed -e 's/^ //g' -e 's/ /./g')"

WEBSITE_DISPLAY_NAME="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'WEBSITEDISPLAYNAME' | /bin/sed 's/_/ /g')"
WEBSITE_DISPLAY_NAME_UPPER="$(/bin/echo "${WEBSITE_DISPLAY_NAME}" | /usr/bin/tr '[:lower:]' '[:upper:]')"
WEBSITE_DISPLAY_NAME_LOWER="$(/bin/echo "${WEBSITE_DISPLAY_NAME}" | /usr/bin/tr '[:upper:]' '[:lower:]')"

CLOUDHOST="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'CLOUDHOST')"
MULTI_REGION="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'MULTIREGION')"
PRIMARY_REGION="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'PRIMARYREGION')"

provider_id=""
if [ "${MULTI_REGION}" = "1" ] && [ "${PRIMARY_REGION}" = "0" ]
then
        provider_id="-${CLOUDHOST}"
fi

period="$(/bin/echo "${1}" | /usr/bin/tr '[:upper:]' '[:lower:]')"
build_machine=""
max_archives=""

case "${2}" in
        build-machine)
                build_machine="build-machine"
                max_archives="${3}"
                ;;
        none|'')
                build_machine=""
                max_archives="${3}"
                ;;
        *[!0-9]*)
                /bin/echo "Error: Invalid second parameter (${2}). Expected 'build-machine', 'none', or numeric max_archives." >&2
                exit 1
                ;;
        *)
                build_machine=""
                max_archives="${2}"
                ;;
esac

if [ -z "${max_archives}" ]
then
        max_archives="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'MAXARCHIVES' 2>/dev/null || true)"
fi
[ -z "${max_archives}" ] && max_archives="5"

case "${max_archives}" in
        ''|*[!0-9]*)
                /bin/echo "Error: max_archives (${max_archives}) must be a non-negative integer." >&2
                exit 1
                ;;
esac

case "${period}" in
        hourly|daily|weekly|monthly|bimonthly|shutdown|manual) ;;
        *)
                /bin/echo "Error: Invalid periodicity (${period}) passed to backup script." >&2
                exit 1
                ;;
esac

bucket_suffix="${period}${provider_id}"
datastore_ops="${HOME}/services/datastore/operations"

lock_script="${HOME}/utilities/remote/ManageTaskLock.sh"
lock_name="webroot-backup-${bucket_suffix}"
lock_ttl="120"
lock_held="0"
heartbeat_pid=""

cleanup_lock() {
        rc=$?
        [ -n "${heartbeat_pid}" ] && /bin/kill "${heartbeat_pid}" 2>/dev/null || true
        [ "${lock_held}" = "1" ] && "${lock_script}" release "${lock_name}" || true
        exit "${rc}"
}
trap cleanup_lock EXIT INT TERM

if [ "${build_machine}" != "build-machine" ]
then
        if ! "${lock_script}" acquire "${lock_name}" "${lock_ttl}"
        then
                /bin/echo "Backup lock (${lock_name}) is currently held by another node; skipping."
                exit 0
        fi
        lock_held="1"

        (
                while /bin/sleep 60
                do
                        "${lock_script}" renew "${lock_name}" "${lock_ttl}" || exit 1
                done
        ) &
        heartbeat_pid=$!
fi
"${datastore_ops}/MountDatastore.sh" "backup-webroot" "distributed" "${bucket_suffix}"

backup_dir="${HOME}/backuparea"
if [ -d "${backup_dir}" ]
then
        /bin/rm -rf "${backup_dir}"
fi

/bin/mkdir -p "${backup_dir}"
cd "${backup_dir}"

# Capture the active delta sync cursor immediately before snapshotting /var/www/html
delta_id_src="${HOME}/runtime/filesystem_sync/webroot-sync/.last_applied_id"
captured_delta_id="0"
if [ -r "${delta_id_src}" ]
then
        captured_delta_id="$(/bin/cat "${delta_id_src}" 2>/dev/null || /bin/echo "0")"
fi
case "${captured_delta_id}" in ''|*[!0-9]*) captured_delta_id="0" ;; esac

/usr/bin/rsync -av /var/www/html/ "${backup_dir}/"

# Remove configured paths excluded from backup in runtime/application.dat
app_dat="${HOME}/runtime/application.dat"
if [ -r "${app_dat}" ]
then
        sub_directory="$(/usr/bin/grep '^WEBROOT_DIRECTORY:' "${app_dat}" | /bin/sed -e 's/^WEBROOT_DIRECTORY://g' -e 's;^/var/www/html/;;' -e 's;^/var/www/html$;;' || true)"
        exclude_list="$(/usr/bin/grep '^EXCLUDE_FROM_BACKUP:' "${app_dat}" | /bin/sed -e 's/^EXCLUDE_FROM_BACKUP://g' -e 's/:/ /g' || true)"

        if [ -n "${exclude_list}" ]
        then
                for excluded in ${exclude_list}
                do
                        if [ -n "${sub_directory}" ]
                        then
                                target_exclude="${backup_dir}/${sub_directory}/${excluded}"
                        else
                                target_exclude="${backup_dir}/${excluded}"
                        fi

                        if [ -e "${target_exclude}" ] || [ -L "${target_exclude}" ]
                        then
                                /bin/rm -rf "${target_exclude}"
                        fi
                done
        fi
fi

# Add integrity verification marker and delta sync cursor to staged webroot
/bin/touch "${backup_dir}/XXXXXX-DO_NOT_REMOVE"
/bin/echo "${captured_delta_id}" > "${backup_dir}/.adt_last_applied_id"

livebackup_dir="${HOME}/livebackup"
if [ ! -d "${livebackup_dir}" ]
then
        /bin/mkdir -p "${livebackup_dir}"
else
        /bin/rm -rf "${livebackup_dir:?}/"*
fi

backup_start_epoch="$(/usr/bin/date +%s)"
backup_file="applicationsourcecode.tar.gz"
archive_path="${livebackup_dir}/${backup_file}"

/usr/bin/tar -czf "${archive_path}" -C "${backup_dir}" .

if [ ! -f "${archive_path}" ]
then
        /bin/echo "Error: Backup file ${archive_path} was not successfully generated." >&2
        exit 1
fi
existing_files="$("${datastore_ops}/ListFromDatastore.sh" "backup-webroot" "${backup_file}" "${bucket_suffix}" | /usr/bin/awk -F'/' '{print $NF}' | /usr/bin/tr -d ' \r' || true)"
if /bin/echo "${existing_files}" | /usr/bin/grep -qx "${backup_file}"
then
        archive_target="${backup_file}.ARCHIVE.$(/bin/date +%Y%m%d%H%M%S)"
        "${datastore_ops}/MoveDatastoreObject.sh" "backup-webroot" "${backup_file}" "${archive_target}" "distributed" "${bucket_suffix}"
fi

/bin/systemd-inhibit --why="Persisting sourcecode to datastore" \
        "${datastore_ops}/PutToDatastore.sh" "backup-webroot" "${archive_path}" \
        "root" "distributed" "no" "${bucket_suffix}"
/bin/rm -rf "${livebackup_dir}"

archive_list="$("${datastore_ops}/ListFromDatastore.sh" "backup-webroot" "${backup_file}" "${bucket_suffix}" | /usr/bin/awk -F'/' '{print $NF}' | /usr/bin/tr -d ' \r' | /usr/bin/grep "^${backup_file}\.ARCHIVE\." | /usr/bin/sort -r || true)"

archive_count="0"
for old_archive in ${archive_list}
do
        archive_count="$((archive_count + 1))"
        if [ "${archive_count}" -gt "${max_archives}" ]
        then
                /bin/echo "Pruning old archive (${archive_count} > ${max_archives}): ${old_archive}"
                "${datastore_ops}/DeleteFromDatastore.sh" "backup-webroot" "${old_archive}" "distributed" "${bucket_suffix}"
        fi
done

"${HOME}/application/backup/VerifyBackupPresent.sh" "${period}"

cd "${HOME}"
if [ -d "${backup_dir}" ]
then
        /bin/rm -rf "${backup_dir}"
fi

if [ "$("${HOME}/utilities/config/CheckConfigValue.sh" SYNCWEBROOTS:1)" = "1" ]
then
        "${HOME}/services/datastore/filesystems-sync/SyncWebrootDeltas.sh" housekeep "/var/www/html" "webroot-sync"
fi

exit 0
