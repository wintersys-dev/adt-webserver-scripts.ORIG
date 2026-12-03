#!/bin/sh
###########################################################################################################
# Description: This script will  install an application sourcecode based on application style, virgin, baseline
# or temporal
# Author: Peter Winter
# Date: 05/02/2017
###########################################################################################################
# License Agreement:
# This file is part of The Agile Deployment Toolkit.
# The Agile Deployment Toolkit is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
# The Agile Deployment Toolkit is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
# You should have received a copy of the GNU General Public License
# along with The Agile Deployment Toolkit.  If not, see <http://www.gnu.org/licenses/>.
#######################################################################################################
#######################################################################################################
#set -x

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

HOME="`/bin/cat /home/homedir.dat`"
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

if ( [ -d /var/www/html ] )
then
        /usr/bin/find /var/www/html -type f -name "*" -delete 2>/dev/null
        /bin/rm -r /var/www/html/.git 2>/dev/null
else
        /bin/mkdir -p /var/www/html
fi

if ( [ "${archive_id}" = "" ] )
then
        #First make sure that the php modules required for the current application are installed to satisfy any checks that are issued during installation
        ${HOME}/installation/InstallApplicationLanguageLibraries.sh ${BUILDOS}
        ${HOME}/application/configuration/ConfigureApplicationLanguageSettings.sh
        ${HOME}/utilities/processing/RunServiceCommand.sh php${PHP_VERSION}-fpm restart 2>/dev/null
fi

${HOME}/installation/InstallApplicationTooling.sh "${BUILDOS}" "pre"

ready_flag="${HOME}/runtime/WEBSERVER_READY"
paused_ready_flag="${ready_flag}.$$"

# Pause syncing if this node was already live and the application is being reinstalled for some reason
if [ -f "${ready_flag}" ]
then
        /bin/mv "${ready_flag}" "${paused_ready_flag}"
fi

# Guarantee WEBSERVER_READY.$$ is restored on ANY exit (success, error, or signal)
restore_webserver_ready() {
        if [ -f "${paused_ready_flag}" ]
        then
                /bin/mv -f "${paused_ready_flag}" "${ready_flag}"
        fi
}

trap 'restore_webserver_ready' EXIT INT TERM HUP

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
        if ( [ ! -d ${HOME}/application_sourcecode ] )
        then
                /bin/mkdir ${HOME}/application_sourcecode
        fi
        /bin/tar xvfz ${HOME}/applicationsourcecode.tar.gz${archive_id} -C ${HOME}/application_sourcecode
        /bin/rm ${HOME}/applicationsourcecode.tar.gz${archive_id}
        /bin/rm -r /var/www/html/* 2>/dev/null
        /bin/mv ${HOME}/application_sourcecode/* /var/www/html
        /bin/mv ${HOME}/application_sourcecode/.* /var/www/html
        /bin/rm -rf ${HOME}/application_sourcecode

        if [ -f /var/www/html/.adt_last_applied_id ]
        then
                /bin/mkdir -p "${HOME}/runtime/filesystem_sync/webroot-sync"
                /bin/mv /var/www/html/.adt_last_applied_id "${HOME}/runtime/filesystem_sync/webroot-sync/.last_applied_id"
                if ( [ -d /var/www/html1 ] )
                then
                        /bin/rm -rf /var/www/html1
                fi
        fi

fi

if [ -f ${paused_ready_flag} ] 
then
        sync_state_dir="${HOME}/runtime/filesystem_sync/${bucket_type}"
        /bin/mkdir -p "${sync_state_dir}"
        if [ -d /var/www/html1 ]
        then
                /bin/rm -rf "/var/www/html1"
        fi

        if [ -f "/var/www/html/.adt_last_applied_id" ]
        then
                /bin/mv -f "/var/www/html/.adt_last_applied_id" "${sync_state_dir}/.last_applied_id"
        else
                /bin/echo "0" > "/var/www/html/.last_applied_id"
        fi
fi


if [ -f "${paused_ready_flag}" ]
then
        /bin/mv -f "${paused_ready_flag}" "${ready_flag}"
fi

if ( [ "`${HOME}/application/monitoring/CheckIfApplicationIsInstalled.sh | /bin/grep 'APPLICATION_INSTALLED:1'`" != "" ] )
then
        /bin/touch ${HOME}/runtime/BESPOKE_APPLICATION_INSTALLED
fi

${HOME}/installation/InstallApplicationTooling.sh "${BUILDOS}" "post"
/bin/touch ${HOME}/runtime/IMMUTABLE-WEBROOT-OFF
/bin/touch ${HOME}/runtime/MUTABLE-WEBROOT-ON
/bin/rm -rf /var/www/html/.git
