#!/bin/sh
#: Name:        SyncFilesystemDeltas.sh
#: Purpose:     Backend-agnostic dispatcher for filesystem delta synchronization.
#:              Routes execution to SyncFilesystemDeltasViaDB.sh or SyncFilesystemDeltasViaS3.sh
#:              based on the explicit per-call backend parameter.
#: Author:      Peter Winter
#: Date:        03/12/2026
#: Version:     1.1
#:
#: Usage:       SyncFilesystemDeltas.sh <db|s3> <sync|housekeep|reset> "<webroot_dir>" [bucket_type] [retention_days]
#:              SyncFilesystemDeltas.sh [-h|--help]
#:              Examples:
#:              SyncFilesystemDeltas.sh db sync "/var/www/html" "webroot-sync"
#:              SyncFilesystemDeltas.sh s3 sync "/etc/wireguard" "wireguard-auth"
#:              SyncFilesystemDeltas.sh s3 housekeep "/var/www/html" "fleet-updates" 14
#:              SyncFilesystemDeltas.sh db reset "/var/www/html" "webroot-sync"
#:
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
else
        /bin/echo "Error: Neither /home/homedir.dat nor /home/buildhome.dat found" >&2
        exit 1
fi

backend="${1}"
if [ -z "${backend}" ]
then
        /bin/echo "Usage: $0 <db|s3> <sync|housekeep|reset> \"<webroot_dir>\" [bucket_type] [retention_days]" >&2
        exit 1
fi
shift 1

deltas_dir="${HOME}/services/datastore/filesystem-deltas"

case "${backend}" in
        db|DB)
                exec "${deltas_dir}/SyncFilesystemDeltasViaDB.sh" "$@"
                ;;
        s3|S3)
                exec "${deltas_dir}/SyncFilesystemDeltasViaS3.sh" "$@"
                ;;
        *)
                /bin/echo "Error: Invalid backend '${backend}' (expected: db or s3)" >&2
                /bin/echo 'Usage: '$0' <db|s3> <sync|housekeep|reset> "<webroot_dir>" [bucket_type] [retention_days]' >&2
                exit 1
                ;;
esac
