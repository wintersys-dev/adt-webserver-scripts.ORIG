#!/bin/sh
#: Name:        EnforcePermissions.sh
#: Purpose:     Enforces hardened ownership and permissions across the toolkit home
#:              directory and application webroot based on mutability state.
#: Author:      Peter Winter
#: Date:        02/12/2026
#: Version:     1.0
#:
#: Usage:       EnforcePermissions.sh [core-only|webroot-only]
#:              EnforcePermissions.sh [-h|--help]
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

HOME="$(/bin/cat /home/homedir.dat)"
export HOME

SERVER_USER="$(/bin/ls -d /home/X*X | /usr/bin/awk -F'/' '{print $NF}')"
APPLICATION="$("${HOME}/utilities/config/ExtractConfigValue.sh" 'APPLICATION')"
mode="${1}"

if [ "${mode}" != "webroot-only" ]
then
        /usr/bin/find "${HOME}" -type d -exec /bin/chmod 755 {} +
        /usr/bin/find "${HOME}" -type f -exec /bin/chmod 750 {} +
        /usr/bin/find "${HOME}" -type d -exec /bin/chown "${SERVER_USER}:root" {} +
        /usr/bin/find "${HOME}" -type f -exec /bin/chown "${SERVER_USER}:root" {} +

        if [ -f "${HOME}/.bashrc" ]
        then
                /bin/chmod 644 "${HOME}/.bashrc"
                /bin/chown "${SERVER_USER}:root" "${HOME}/.bashrc"
        fi

        if [ -f "${HOME}/runtime/webserver_configuration_settings.dat" ]
        then
                /bin/chmod 660 "${HOME}/runtime/webserver_configuration_settings.dat"
        fi

        if [ -f "${HOME}/runtime/software.dat" ]
        then
                /bin/chmod 660 "${HOME}/runtime/software.dat"
        fi

        /bin/chown -R "${SERVER_USER}:${SERVER_USER}" "${HOME}/.ssh"
        /bin/chmod 700 "${HOME}/.ssh"
        /bin/chmod 600 "${HOME}/.ssh/id_"* 2>/dev/null || true
        /bin/chmod 600 "${HOME}/.ssh/authorized_keys" 2>/dev/null || true
        /bin/chmod 644 "${HOME}/.ssh/"*.pub 2>/dev/null || true
        /bin/chmod go-w "${HOME}"
fi

if [ "${mode}" != "core-only" ]
then
        dir_perms="550"
        file_perms="440"
        owner_perms="root:www-data"
        config_perms="440"

        if [ -f "${HOME}/runtime/IMMUTABLE-WEBROOT-ON" ]
        then
                dir_perms="550"
                file_perms="440"
                owner_perms="root:www-data"
                config_perms="440"
        elif [ -f "${HOME}/runtime/MUTABLE-WEBROOT-ON" ]
        then
                dir_perms="770"
                file_perms="660"
                owner_perms="www-data:www-data"
                config_perms="600"
        fi

        config_file="$(/bin/grep "^CONFIG_FILE:" "${HOME}/runtime/application.dat" | /usr/bin/awk -F':' '{print $NF}')"
        if [ -n "${config_file}" ] && [ -f "${config_file}" ]
        then
                /bin/chmod "${config_perms}" "${config_file}"
        fi

        webroot_directory="$(/bin/grep "^WEBROOT_DIRECTORY:" "${HOME}/runtime/application.dat" | /usr/bin/awk -F':' '{print $NF}')"
        if [ -z "${webroot_directory}" ]
        then
                webroot_directory="/var/www/html/${APPLICATION}"
        fi

        if [ -d "${webroot_directory}" ]
        then
                /bin/chown -R "${owner_perms}" "${webroot_directory}"
                /usr/bin/find "${webroot_directory}" -type d -exec /bin/chmod "0${dir_perms}" {} + &
                /usr/bin/find "${webroot_directory}" -type f -exec /bin/chmod "0${file_perms}" {} + &
                wait
        fi

        [ -d "${HOME}/ssl" ] && /bin/chown -R www-data:www-data "${HOME}/ssl"

        if [ -f "${webroot_directory}/adt-probe.php" ]
        then
                /bin/chmod 440 "${webroot_directory}/adt-probe.php"
        fi

        if [ -f "${HOME}/runtime/DBaaS_CERT" ]
        then
                /bin/chown www-data:www-data "${HOME}/runtime/DBaaS_CERT"
        fi
fi

exit 0

