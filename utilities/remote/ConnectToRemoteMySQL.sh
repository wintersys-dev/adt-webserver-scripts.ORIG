#!/bin/sh
######################################################################################
# Author: Peter Winter
# Date :  07/06/2021
# Description: Connect to the remote MySQL or MariaDB database and execute a query if 
# present. It uses the provided credentials that are part of the build process.
# Set ADT_DB_NAME in the environment to target an alternate database (e.g. adt_ops).
#####################################################################################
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
# along with The Agile Deployment Toolkit.  If not, see <http://gnu.org>.
#######################################################################################
#######################################################################################
#set -x

if ( [ "`/usr/bin/hostname | /bin/grep "\-rp-"`" != "" ] || [ "`/usr/bin/hostname | /bin/grep "\-auth-"`" != "" ] )
then
        /bin/echo "Can't connect to database from this machine type"
        exit
fi

SERVER_USER="`${HOME}/utilities/config/ExtractConfigValue.sh 'SERVERUSER'`"
SERVER_USER_PASSWORD="`${HOME}/utilities/config/ExtractConfigValue.sh 'SERVERUSERPASSWORD'`"
DATABASE_INSTALLATION_TYPE="`${HOME}/utilities/config/ExtractConfigValue.sh 'DATABASEINSTALLATIONTYPE'`"
SUDO="/bin/echo ${SERVER_USER_PASSWORD} | /usr/bin/sudo -S "

verify_cert=""
ssl=""
if ( [ "${DATABASE_INSTALLATION_TYPE}" = "Maria" ] )
then
        mysql="/usr/bin/mariadb"
        ssl=" --ssl "
elif ( [ "${DATABASE_INSTALLATION_TYPE}" = "MySQL" ] )
then
        mysql="/usr/bin/mysql"
        ssl=" --ssl "
elif ( [ "${DATABASE_INSTALLATION_TYPE}" = "DBaaS" ] )
then
        if ( [ -f /usr/bin/mariadb ] )
        then
                mysql="/usr/bin/mariadb"
                verify_cert=" --ssl-verify-server-cert=true --ssl-ca ${HOME}/runtime/DBaaS_CERT "
        elif ( [ -f /usr/bin/mysql ] )
        then
                mysql="/usr/bin/mysql"
                verify_cert=" --ssl-mode=VERIFY_IDENTITY --ssl-ca ${HOME}/runtime/DBaaS_CERT "
        fi
fi

num_args="$#"
count="1"
sql_command=""

while ( [ "${num_args}" != "0" ] && [ "${count}" -le "${num_args}" ] )
do
        sql_command="${sql_command} ${1}"
        count="`/usr/bin/expr ${count} + 1`"
        shift 
done

DB_U="`${HOME}/utilities/config/ExtractConfigValue.sh 'DBUSERNAME'`"
DB_P="`${HOME}/utilities/config/ExtractConfigValue.sh 'DBPASSWORD'`"

if ( [ "`/bin/echo ${DB_U} | /bin/grep ':::'`" != "" ] )
then
        DB_U="`/bin/echo ${DB_U} | /usr/bin/awk -F':::' '{print $1}'`"
fi
if ( [ "`/bin/echo ${DB_P} | /bin/grep ':::'`" != "" ] )
then
        DB_P="`/bin/echo ${DB_P} | /bin/awk -F':::' '{print $1}'`"
fi

if [ -n "${ADT_DB_NAME}" ]
then
        DB_N="${ADT_DB_NAME}"
else
        DB_N="`${HOME}/utilities/config/ExtractConfigValue.sh 'DBNAME'`"
fi

if ( [ "`${HOME}/utilities/config/CheckConfigValue.sh DATABASEINSTALLATIONTYPE:DBaaS`" = "1" ] )
then
        HOST="`${HOME}/utilities/config/ExtractConfigValue.sh 'DBIDENTIFIER'`"
else
        if ( [ ! -f ${HOME}/runtime/DATABASE_IP ] )
        then
                HOST="`${HOME}/services/datastore/config/wrapper/ListFromDatastore.sh "config" "databaseip/*"`"
                if ( [ "${HOST}" != "" ] )
                then
                        /bin/echo ${HOST} > ${HOME}/runtime/DATABASE_IP
                fi
        else
                HOST="`/bin/cat ${HOME}/runtime/DATABASE_IP`"
        fi
fi

DB_PORT="`${HOME}/utilities/config/ExtractConfigValue.sh 'DBPORT'`"

credentials_file=${HOME}/.mysql-credentials.cnf
/bin/echo "[client]" > ${credentials_file}
/bin/echo "user=${DB_U}" >> ${credentials_file}
/bin/echo "password=${DB_P}" >> ${credentials_file}
/bin/echo "port=${DB_PORT}" >> ${credentials_file}
/bin/echo "host=${HOST}" >> ${credentials_file}
/bin/chmod 600 ${credentials_file}

if ( [ "${sql_command}" != "" ]  )
then
        ${mysql} --defaults-extra-file=${credentials_file} ${ssl} ${verify_cert} --silent -N --raw -A ${DB_N} -e "${sql_command}"
else
        ${mysql} --defaults-extra-file=${credentials_file} ${ssl} ${verify_cert} -A ${DB_N}
fi



