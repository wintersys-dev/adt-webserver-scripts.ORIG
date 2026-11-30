#!/bin/sh
#: Name:        ManageTaskLock.sh
#: Purpose:     Atomic distributed task mutex using ADT's native remote database connection utilities.
#: Author:      Peter Winter
#: Date:        30/11/2026
#: Version:     1.0
#:
#: Usage:       ManageTaskLock.sh "<action>" "<task_name>" [ttl_seconds]
#:              ManageTaskLock.sh [-h|--help]
#:  Acquire: ./ManageTaskLock.sh acquire "<task_name>" [ttl_seconds]
#:  Renew:   ./ManageTaskLock.sh renew   "<task_name>" [ttl_seconds]
#:  Release: ./ManageTaskLock.sh release "<task_name>"
#:
#: Parameters:
#:   $1         [Required] Lock action (acquire, renew, release)
#:   $2         [Required] Logical lock identifier (sanitized automatically)
#:   $3         [Optional] Lease duration in seconds (defaults to 900)
#:
#: Environment:
#:   HOME       Resolved automatically from /home/homedir.dat
#:
#: Dependencies:
#:   - /home/homedir.dat
#:   - ${HOME}/utilities/config/ExtractConfigValue.sh
#:   - ${HOME}/utilities/remote/ConnectToRemoteMySQL.sh
#:   - ${HOME}/utilities/remote/ConnectToRemotePostgres.sh
#:   - External binaries: cat, echo, grep, cut, sed, tr, printf, hostname
#:
#: Exit Codes:
#:   0          Lock acquired, renewed, or released successfully
#:   1          Lock is currently held by another node or lease has expired
#:   2          Missing/invalid arguments or missing toolkit root configuration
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

# Render self-extracting help documentation when -h or --help is supplied
if [ "${1}" = "-h" ] || [ "${1}" = "--help" ]
then
        /usr/bin/grep '^#:' "$0" | /usr/bin/cut -c 4-
        exit 0
fi

# Validate required action and task name parameters
action="${1}"
task_name="${2}"
ttl="${3:-900}"

if [ -z "${action}" ] || [ -z "${task_name}" ]
then
        /bin/echo "Usage: $0 <acquire|renew|release> <task_name> [ttl_seconds]" >&2
        exit 2
fi

case "${ttl}" in
        ''|*[!0-9]*)
                /bin/echo "Error: ttl_seconds must be a positive integer." >&2
                exit 2
                ;;
esac

# Resolve the toolkit root directory from the server tracking file
if [ -r /home/homedir.dat ]
then
        HOME="$(/bin/cat /home/homedir.dat)"
        export HOME
else
        /bin/echo "Error: Application root configuration file missing at /home/homedir.dat" >&2
        exit 2
fi

config_extractor="${HOME}/utilities/config/ExtractConfigValue.sh"
remote_utils="${HOME}/utilities/remote"
node_id="$(/bin/hostname)"

DB_TYPE="$("${config_extractor}" 'DATABASEINSTALLATIONTYPE')"
DB_DBAAS_TYPE="$("${config_extractor}" 'DATABASEDBaaSINSTALLATIONTYPE')"
safe_task="$(/bin/echo "${task_name}" | /bin/sed 's/[^a-zA-Z0-9_.-]/_/g')"

if /bin/echo "${DB_TYPE} ${DB_DBAAS_TYPE}" | /bin/grep -qi "postgres"
then
        pg_conn="${remote_utils}/ConnectToRemotePostgres.sh"

        case "${action}" in
                acquire)
                        won="$({
                                /usr/bin/printf '\\c adt_ops\n'
                                /usr/bin/printf '\\t on\n'
                                /bin/echo "WITH upserted AS (
                                        INSERT INTO adt_task_locks (task_name, locked_by, acquired_at, expires_at)
                                        VALUES ('${safe_task}', '${node_id}', EXTRACT(EPOCH FROM NOW())::BIGINT, EXTRACT(EPOCH FROM NOW())::BIGINT + ${ttl})
                                        ON CONFLICT (task_name) DO UPDATE
                                                SET locked_by   = EXCLUDED.locked_by,
                                                    acquired_at = EXCLUDED.acquired_at,
                                                    expires_at  = EXCLUDED.expires_at
                                                WHERE adt_task_locks.expires_at < EXTRACT(EPOCH FROM NOW())::BIGINT
                                        RETURNING locked_by
                                )
                                SELECT COUNT(*) FROM upserted WHERE locked_by = '${node_id}';"
                        } | "${pg_conn}" 2>/dev/null | /usr/bin/tr -d ' ' | /bin/grep -x '1')"

                        if [ "${won}" = "1" ]
                        then
                                exit 0
                        else
                                exit 1
                        fi
                        ;;
                renew)
                        renewed="$({
                                /usr/bin/printf '\\c adt_ops\n'
                                /usr/bin/printf '\\t on\n'
                                /bin/echo "WITH updated AS (
                                        UPDATE adt_task_locks
                                        SET expires_at = EXTRACT(EPOCH FROM NOW())::BIGINT + ${ttl}
                                        WHERE task_name = '${safe_task}'
                                          AND locked_by = '${node_id}'
                                          AND expires_at >= EXTRACT(EPOCH FROM NOW())::BIGINT
                                        RETURNING 1
                                )
                                SELECT COUNT(*) FROM updated;"
                        } | "${pg_conn}" 2>/dev/null | /usr/bin/tr -d ' ' | /bin/grep -x '1')"

                        if [ "${renewed}" = "1" ]
                        then
                                exit 0
                        else
                                exit 1
                        fi
                        ;;
                release)
                        {
                                /usr/bin/printf '\\c adt_ops\n'
                                /bin/echo "DELETE FROM adt_task_locks WHERE task_name = '${safe_task}' AND locked_by = '${node_id}';"
                        } | "${pg_conn}" >/dev/null 2>&1
                        exit 0
                        ;;
                *)
                        /bin/echo "Error: Unknown action (${action})." >&2
                        exit 2
                        ;;
        esac
else
        mysql_conn="${remote_utils}/ConnectToRemoteMySQL.sh"

        case "${action}" in
                acquire)
                        won="$(/bin/echo "
                        INSERT INTO adt_ops.adt_task_locks (task_name, locked_by, acquired_at, expires_at)
                        VALUES ('${safe_task}', '${node_id}', UNIX_TIMESTAMP(), UNIX_TIMESTAMP() + ${ttl})
                        ON DUPLICATE KEY UPDATE
                                locked_by   = IF(expires_at < UNIX_TIMESTAMP(), VALUES(locked_by), locked_by),
                                acquired_at = IF(expires_at < UNIX_TIMESTAMP(), VALUES(acquired_at), acquired_at),
                                expires_at  = IF(expires_at < UNIX_TIMESTAMP(), VALUES(expires_at), expires_at);
                        SELECT IF(ROW_COUNT() > 0, 1, 0);" | "${mysql_conn}" 2>/dev/null | /usr/bin/tr -d ' |+-' | /bin/grep -x '1')"

                        if [ "${won}" = "1" ]
                        then
                                exit 0
                        else
                                exit 1
                        fi
                        ;;
                renew)
                        renewed="$(/bin/echo "
                        UPDATE adt_ops.adt_task_locks
                        SET expires_at = UNIX_TIMESTAMP() + ${ttl}
                        WHERE task_name = '${safe_task}'
                          AND locked_by = '${node_id}'
                          AND expires_at >= UNIX_TIMESTAMP();
                        SELECT COUNT(*) FROM adt_ops.adt_task_locks
                        WHERE task_name = '${safe_task}'
                          AND locked_by = '${node_id}'
                          AND expires_at >= UNIX_TIMESTAMP();" | "${mysql_conn}" 2>/dev/null | /usr/bin/tr -d ' |+-' | /bin/grep -x '1')"

                        if [ "${renewed}" = "1" ]
                        then
                                exit 0
                        else
                                exit 1
                        fi
                        ;;
                release)
                        /bin/echo "DELETE FROM adt_ops.adt_task_locks WHERE task_name = '${safe_task}' AND locked_by = '${node_id}';" | "${mysql_conn}" >/dev/null 2>&1
                        exit 0
                        ;;
                *)
                        /bin/echo "Error: Unknown action (${action})." >&2
                        exit 2
                        ;;
        esac
fi

