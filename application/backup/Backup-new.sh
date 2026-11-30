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

# Normalize and validate backup periodicity
period="$(/bin/echo "${1}" | /usr/bin/tr '[:upper:]' '[:lower:]')"
build_machine="${2}"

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
        if [ -n "${heartbeat_pid}" ]
        then
                /bin/kill "${heartbeat_pid}" 2>/dev/null || true
        fi
        if [ "${lock_held}" = "1" ]
        then
                "${lock_script}" release "${lock_name}" || true
        fi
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

backup_file="applicationsourcecode.tar.gz"
archive_path="${livebackup_dir}/${backup_file}"

/usr/bin/tar -czf "${archive_path}" -C "${backup_dir}" .

if [ ! -f "${archive_path}" ]
then
        /bin/echo "Error: Backup file ${archive_path} was not successfully generated." >&2
        exit 1
fi

# Rotate any existing backup archive in the datastore and upload the new archive
if [ -n "$("${datastore_ops}/ListFromDatastore.sh" "backup-webroot" "${backup_file}" "${bucket_suffix}")" ]
then
        archive_target="${backup_file}.ARCHIVE.$(/usr/bin/date +%F-%Hhr)"
        "${datastore_ops}/MoveDatastoreObject.sh" "backup-webroot" "${backup_file}" "${archive_target}" "distributed" "${bucket_suffix}"
fi

/bin/systemd-inhibit --why="Persisting sourcecode to datastore" "${datastore_ops}/PutToDatastore.sh" "backup-webroot" "${archive_path}" "root" "distributed" "no" "${bucket_suffix}"
/bin/rm -rf "${livebackup_dir}"

# Verify backup presence in datastore and clean up staging area
"${HOME}/application/backup/VerifyBackupPresent.sh" "${period}"

cd "${HOME}"
if [ -d "${backup_dir}" ]
then
        /bin/rm -rf "${backup_dir}"
fi

if [ "$("${HOME}/utilities/config/CheckConfigValue.sh" SYNCWEBROOTS:1)" = "1" ]
then
        "${HOME}/services/datastore/filesystems-sync/heavyweight/DeleteHistoricalAdditions.sh" "/var/www/html"
fi

exit 0
