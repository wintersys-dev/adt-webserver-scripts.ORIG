#!/bin/sh
#: Name:        InstallApplication.sh
#: Purpose:     Installs or restores application source code into /var/www/html
#:              from virgin, baseline git repository, or S3 temporal backup archives,
#:              safely pausing delta sync and realigning the sync cursor on restore.
#: Author:      Peter Winter
#: Date:        03/12/2026
#: Version:     10
#:
#: Usage:       InstallApplication.sh [archive_id]
#:              InstallApplication.sh [-h|--help]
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

if [ ! -r /home/homedir.dat ]
then
        /bin/echo "Error: /home/homedir.dat missing" >&2
        exit 1
fi

HOME="`/bin/cat /home/homedir.dat`"

if ( [ ! -d ${HOME}/logs/application_installation ] )
then
        /bin/mkdir -p ${HOME}/logs/application_installation
fi

log_file="installation_out_`/bin/date | /bin/sed 's/ //g'`"
err_file="installation_err_`/bin/date | /bin/sed 's/ //g'`"

/bin/echo "Log file is at: ${HOME}/logs/application_installation/${log_file}"
/bin/echo "Error file is at: ${HOME}/logs/application_installation/${err_file}"

exec 1>>${HOME}/logs/application_installation/${log_file}
exec 2>>${HOME}/logs/application_installation/${err_file}

archive_id="${1}"

if ( [ "${archive_id}" != "" ] )
then
        archive_id="`/bin/echo ${archive_id} | /bin/sed 's/archive/ARCHIVE/g'`"
        archive_id="`/bin/echo .${archive_id} | /bin/sed -e 's/_/-/g' -e 's/ARCHIVE-/ARCHIVE\./g'`"
fi

WEBSITE_URL="`${HOME}/utilities/config/ExtractConfigValue.sh 'WEBSITEURL'`"
BUILD_ARCHIVE_CHOICE="`${HOME}/utilities/config/ExtractConfigValue.sh 'BUILDARCHIVECHOICE'`"
BUILDOS="`${HOME}/utilities/config/ExtractConfigValue.sh 'BUILDOS'`"
PHP_VERSION="`${HOME}/utilities/config/ExtractConfigValue.sh 'PHPVERSION'`"
WEBSITE_SUBDOMAIN="`/bin/echo ${WEBSITE_URL} | /usr/bin/awk -F'.' '{print $1}'`"
APPLICATION="`${HOME}/utilities/config/ExtractConfigValue.sh 'APPLICATION'`"
APPLICATION_REPOSITORY_PROVIDER="`${HOME}/utilities/config/ExtractConfigValue.sh 'APPLICATIONREPOSITORYPROVIDER'`"
APPLICATION_REPOSITORY_OWNER="`${HOME}/utilities/config/ExtractConfigValue.sh 'APPLICATIONREPOSITORYOWNER'`"
APPLICATION_REPOSITORY_USERNAME="`${HOME}/utilities/config/ExtractConfigValue.sh 'APPLICATIONREPOSITORYUSERNAME'`"
APPLICATION_REPOSITORY_TOKEN="`${HOME}/utilities/config/ExtractConfigValue.sh 'APPLICATIONREPOSITORYTOKEN'`"
APPLICATION_BASELINE_SOURCECODE_REPOSITORY="`${HOME}/utilities/config/ExtractConfigValues.sh 'APPLICATIONBASELINESOURCECODEREPOSITORY' 'stripped' | /bin/sed 's/ /:/g'`"

ready_flag="${HOME}/runtime/WEBSERVER_READY"
paused_ready_flag="${ready_flag}.$$"

# Pause syncing BEFORE touching /var/www/html if this node is already live
if [ -f "${ready_flag}" ]
then
        /bin/mv -f "${ready_flag}" "${paused_ready_flag}"
fi

# Guarantee WEBSERVER_READY.$$ is restored on ANY exit (success, error, or signal)
restore_webserver_ready() {
        if [ -f "${paused_ready_flag}" ]
        then
                /bin/mv -f "${paused_ready_flag}" "${ready_flag}"
        fi
}

trap 'restore_webserver_ready' EXIT INT TERM HUP

if ( [ -d /var/www/html ] )
then
        /usr/bin/find /var/www/html -mindepth 1 -delete 2>/dev/null
else
        /bin/mkdir -p /var/www/html
fi

if ( [ "${archive_id}" = "" ] )
then
        # First make sure that the php modules required for the current application are installed to satisfy any checks that are issued during installation
        ${HOME}/installation/InstallApplicationLanguageLibraries.sh ${BUILDOS}
        ${HOME}/application/configuration/ConfigureApplicationLanguageSettings.sh
        ${HOME}/utilities/processing/RunServiceCommand.sh php${PHP_VERSION}-fpm restart 2>/dev/null
fi

${HOME}/installation/InstallApplicationTooling.sh "${BUILDOS}" "pre"

cd /var/www/html

if ( [ "`${HOME}/utilities/config/CheckConfigValue.sh BUILDARCHIVECHOICE:virgin`" = "1" ] && [ "${BUILD_ARCHIVE_CHOICE}" = "virgin" ] && [ "${APPLICATION}" != "none" ] )
then
        ${HOME}/application/installation/InstallVirginApplication.sh
elif ( [ "`${HOME}/utilities/config/CheckConfigValue.sh BUILDARCHIVECHOICE:baseline`" = "1" ] && [ "${BUILD_ARCHIVE_CHOICE}" = "baseline" ] )
then
        export REPOSITORY_TOKEN="${APPLICATION_REPOSITORY_TOKEN}"
        ${HOME}/services/git/CloneRepository.sh "${APPLICATION_BASELINE_SOURCECODE_REPOSITORY}" "main" "/var/www/html"
        unset REPOSITORY_TOKEN
        ${HOME}/application/branding/ApplyApplicationBranding.sh
elif ( [ "`/bin/echo 'hourly daily weekly monthly bimonthly' | /bin/grep ${BUILD_ARCHIVE_CHOICE}`" != "" ] )
then
        cd ${HOME}
        ${HOME}/services/datastore/operations/GetFromDatastore.sh "backup-webroot" "applicationsourcecode.tar.gz${archive_id}" "." "${BUILD_ARCHIVE_CHOICE}"
        /bin/tar xzf "${HOME}/applicationsourcecode.tar.gz${archive_id}" -C /var/www/html
        /bin/rm -f "${HOME}/applicationsourcecode.tar.gz${archive_id}"
fi

# Reset shadow directory and align sync cursor if webroot syncing is enabled
if [ "`${HOME}/utilities/config/CheckConfigValue.sh SYNCWEBROOTS:1`" = "1" ]
then
        /bin/rm -rf /var/www/html1
        restored_last_id="0"
        if [ -f /var/www/html/.adt_last_applied_id ]
        then
                restored_last_id="$(/bin/cat /var/www/html/.adt_last_applied_id 2>/dev/null || /bin/echo "0")"
                /bin/rm -f /var/www/html/.adt_last_applied_id
        fi

        for sync_state_dir in "${HOME}/runtime/filesystem_sync/webroot-sync" "${HOME}/runtime/filesystem_sync_s3/webroot-sync"
        do
                /bin/mkdir -p "${sync_state_dir}"
                /bin/echo "${restored_last_id}" > "${sync_state_dir}/.last_applied_id"
                if [ -f "${paused_ready_flag}" ]
                then
                        /bin/touch "${sync_state_dir}/.reinstalled"
                fi
        done
else
        /bin/rm -f /var/www/html/.adt_last_applied_id
fi


if ( [ "`${HOME}/application/monitoring/CheckIfApplicationIsInstalled.sh | /bin/grep 'APPLICATION_INSTALLED:1'`" != "" ] )
then
        /bin/touch ${HOME}/runtime/BESPOKE_APPLICATION_INSTALLED
fi

${HOME}/installation/InstallApplicationTooling.sh "${BUILDOS}" "post"
/bin/touch ${HOME}/runtime/IMMUTABLE-WEBROOT-OFF
/bin/touch ${HOME}/runtime/MUTABLE-WEBROOT-ON
/bin/rm -rf /var/www/html/.git

# Re-enable syncing if this was a reinstall on a live node
restore_webserver_ready
