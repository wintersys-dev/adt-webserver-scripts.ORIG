#!/bin/sh
#: Name:        Backup.sh
#: Purpose:     Synchronizes the active webroot, strips excluded paths, archives it, and uploads to the datastore.
#: Author:      Peter Winter
#: Date:        30/11/2026
#: Version:     1.3
#:
#: Usage:       Backup.sh "<periodicity>" ["build-machine"|"none"] [max_archives]
#:              Backup.sh [-h|--help]
#:
#: Parameters:
#:   $1         [Required] Backup periodicity (hourly, daily, weekly, monthly, bimonthly, shutdown, manual)
#:   $2         [Optional] Pass "build-machine" to bypass the distributed task lock, "none" for standard mode, or omit
#:   $3         [Optional] Number of rotated archives to retain (defaults to MAXARCHIVES config or 5)
#:
#: Environment:
#:   HOME       Resolved automatically from /home/homedir.dat
#:
#: Dependencies:
#:   - /home/homedir.dat
#:   - ${HOME}/runtime/WEBSERVER_READY
#:   - ${HOME}/runtime/application.dat
#:   - ${HOME}/utilities/processing/GetIP.sh
#:   - ${HOME}/utilities/config/ExtractConfigValue.sh
#:   - ${HOME}/utilities/config/CheckConfigValue.sh
#:   - ${HOME}/utilities/remote/ManageTaskLock.sh
#:   - ${HOME}/services/datastore/config/wrapper/ListFromDatastore.sh
#:   - ${HOME}/services/datastore/operations/MountDatastore.sh
#:   - ${HOME}/services/datastore/operations/ListFromDatastore.sh
#:   - ${HOME}/services/datastore/operations/PutToDatastore.sh
#:   - ${HOME}/services/datastore/operations/MoveDatastoreObject.sh
#:   - ${HOME}/services/datastore/operations/DeleteFromDatastore.sh
#:   - ${HOME}/application/backup/VerifyBackupPresent.sh
#:   - ${HOME}/services/datastore/filesystems-sync/heavyweight/DeleteHistoricalAdditions.sh
#:   - External binaries: cat, echo, grep, cut, sed, awk, tr, date, mkdir, rm, touch, rsync, tar, sort, systemd-inhibit, sleep, kill
#:
#: Exit Codes:
#:   0          Webroot backup completed and verified (or skipped safely due to lock contention/readiness state)
#:   1          Missing arguments, invalid periodicity/retention count, or archive generation failure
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
#set -x
set -e

# Render self-extracting help documentation when -h or --help is supplied
if [ "${1}" = "-h" ] || [ "${1}" = "--help" ]
then
        /usr/bin/grep '^#:' "$0" | /usr/bin/cut -c 4-
        exit 0
fi

# Resolve the toolkit root directory from the server tracking file
if [ -r /home/homedir.dat ]
then
        HOME="$(/bin/cat /home/homedir.dat)"
        export HOME
else
        /bin/echo "Application root configuration file missing at /home/homedir.dat" >&2
        exit 1
fi

# Validate required periodicity argument before redirecting output
if [ -z "${1}" ]
then
        /bin/echo "Error: This script needs to be run with the <build periodicity> parameter." >&2
        /bin/echo "Usage: $0 <hourly|daily|weekly|monthly|bimonthly|shutdown|manual> [build-machine|none] [max_archives]" >&2
        exit 1
fi

# Abort silently if installation is incomplete or the webserver is not yet ready
if [ -z "$("${HOME}/services/datastore/config/wrapper/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")" ]
then
        exit 0
fi

if [ ! -f "${HOME}/runtime/WEBSERVER_READY" ]
then
        exit 0
fi

machine_ip="$("${HOME}/utilities/processing/GetIP.sh")"

# Initialize backup log directory and redirect stdout/stderr to timestamped log files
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
# Extract website and multi-region configuration values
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

# Normalize and validate backup periodicity and optional parameters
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
if [ -z "${max_archives}" ]
then
        max_archives="5"
fi

case "${max_archives}" in
        ''|*[!0-9]*)
                /bin/echo "Error: max_archives (${max_archives}) must be a non-negative integer." >&2
                exit 1
                ;;
esac

case "${period}" in
        hourly|daily|weekly|monthly|bimonthly|shutdown|manual)
                ;;
        *)
                /bin/echo "Error: Invalid periodicity (${period}) passed to backup script." >&2
                exit 1
                ;;
esac

bucket_suffix="${period}${provider_id}"
datastore_ops="${HOME}/services/datastore/operations"

# Acquire atomic distributed task lock unless explicitly bypassed by build-machine
lock_script="${HOME}/utilities/remote/ManageTaskLock.sh"
lock_name="webroot-backup-${bucket_suffix}"
lock_ttl="120"
lock_held="0"
heartbeat_pid=""

cleanup_lock() {
        rc=$?
        if [ -n "${heartbeat_pid}" ]
        then
                /bin/kill "${heartbeat_pid}" 2>/dev/null || true
        fi
        if [ "${lock_held}" = "1" ]
        then
                "${lock_script}" release "${lock_name}" || true
        fi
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

        # Renew lock lease every 60 seconds while rsync/tar/upload are in progress
        (
                while /bin/sleep 60
                do
                        "${lock_script}" renew "${lock_name}" "${lock_ttl}" || exit 1
                done
        ) &
        heartbeat_pid=$!
fi
# Mount target webroot backup datastore
"${datastore_ops}/MountDatastore.sh" "backup-webroot" "distributed" "${bucket_suffix}"

# Prepare clean local staging workspace and synchronize active webroot
backup_dir="${HOME}/backuparea"
if [ -d "${backup_dir}" ]
then
        /bin/rm -rf "${backup_dir}"
fi

/bin/mkdir -p "${backup_dir}"
cd "${backup_dir}"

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

# Add integrity verification marker file to staged webroot
/bin/touch "${backup_dir}/XXXXXX-DO_NOT_REMOVE"

# Create compressed tarball of the entire staged webroot (including dotfiles)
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

# Rotate any existing active backup archive in the datastore
existing_files="$("${datastore_ops}/ListFromDatastore.sh" "backup-webroot" "${backup_file}" "${bucket_suffix}" | /usr/bin/awk -F'/' '{print $NF}' | /usr/bin/tr -d ' \r' || true)"
if /bin/echo "${existing_files}" | /usr/bin/grep -qx "${backup_file}"
then
        archive_target="${backup_file}.ARCHIVE.$(/bin/date +%Y%m%d%H%M%S)"
        "${datastore_ops}/MoveDatastoreObject.sh" "backup-webroot" "${backup_file}" "${archive_target}" "distributed" "${bucket_suffix}"
fi

# Upload the new active archive
/bin/systemd-inhibit --why="Persisting sourcecode to datastore" "${datastore_ops}/PutToDatastore.sh" "backup-webroot" "${archive_path}" "root" "distributed" "no" "${bucket_suffix}"
/bin/rm -rf "${livebackup_dir}"

# Prune rotated archives older than the most recent ${max_archives}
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

# Verify backup presence in datastore and clean up staging area
"${HOME}/application/backup/VerifyBackupPresent.sh" "${period}"

cd "${HOME}"
if [ -d "${backup_dir}" ]
then
        /bin/rm -rf "${backup_dir}"
fi

if [ "$("${HOME}/utilities/config/CheckConfigValue.sh" SYNCWEBROOTS:1)" = "1" ]
then
        "${HOME}/services/datastore/filesystems-sync/heavyweight/DeleteHistoricalAdditions.sh" "/var/www/html" "webroot-sync" "${backup_start_epoch}"
fi

exit 0

