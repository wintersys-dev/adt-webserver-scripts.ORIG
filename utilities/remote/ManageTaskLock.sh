#!/bin/sh
################################################################################
# Description: Atomic distributed task mutex using ADT's native database
#              connection utilities (ConnectToRemoteMySQL.sh / ConnectToRemotePostgres.sh).
#
# Usage:
#   Acquire: ./ManageTaskLock.sh acquire "<task_name>" [ttl_seconds]
#   Renew:   ./ManageTaskLock.sh renew   "<task_name>" [ttl_seconds]
#   Release: ./ManageTaskLock.sh release "<task_name>"
################################################################################

ACTION="$1"
TASK_NAME="$2"
TTL="${3:-900}"

if [ -z "${ACTION}" ] || [ -z "${TASK_NAME}" ]; then
        /bin/echo "Usage: $0 <acquire|renew|release> <task_name> [ttl_seconds]" >&2
        exit 2
fi

case "${TTL}" in
        ''|*[!0-9]*)
                /bin/echo "Error: ttl_seconds must be a positive integer." >&2
                exit 2
                ;;
esac

HOME="`/bin/cat /home/homedir.dat`"
CONFIG="${HOME}/utilities/config/ExtractConfigValue.sh"
REMOTE_UTILS="${HOME}/utilities/remote"
NODE_ID="`/bin/hostname`"

DB_TYPE="`${CONFIG} 'DATABASEINSTALLATIONTYPE'`"
DB_DBAAS_TYPE="`${CONFIG} 'DATABASEDBaaSINSTALLATIONTYPE'`"
SAFE_TASK="`/bin/echo "${TASK_NAME}" | /bin/sed 's/[^a-zA-Z0-9_.-]/_/g'`"

if /bin/echo "${DB_TYPE} ${DB_DBAAS_TYPE}" | /bin/grep -qi "postgres"; then
        PG_CONN="${REMOTE_UTILS}/ConnectToRemotePostgres.sh"

        case "${ACTION}" in
                acquire)
                        WON="`{
                                /usr/bin/printf '\\c adt_ops\n'
                                /usr/bin/printf '\\t on\n'
                                /bin/echo "WITH upserted AS (
                                        INSERT INTO adt_task_locks (task_name, locked_by, acquired_at, expires_at)
                                        VALUES ('${SAFE_TASK}', '${NODE_ID}', EXTRACT(EPOCH FROM NOW())::BIGINT, EXTRACT(EPOCH FROM NOW())::BIGINT + ${TTL})
                                        ON CONFLICT (task_name) DO UPDATE
                                        SET locked_by   = EXCLUDED.locked_by,
                                        acquired_at = EXCLUDED.acquired_at,
                                        expires_at  = EXCLUDED.expires_at
                                        WHERE adt_task_locks.expires_at < EXTRACT(EPOCH FROM NOW())::BIGINT
                                        RETURNING locked_by
                                )
                                SELECT COUNT(*) FROM upserted WHERE locked_by = '${NODE_ID}';"
                        } | "${PG_CONN}" 2>/dev/null | /usr/bin/tr -d ' ' | /bin/grep -x '1'`"
                [ "${WON}" = "1" ] && exit 0 || exit 1
                ;;
        renew)
                RENEWED="`{
                        /usr/bin/printf '\\c adt_ops\n'
                        /usr/bin/printf '\\t on\n'
                        /bin/echo "WITH updated AS (
                                UPDATE adt_task_locks
                                SET expires_at = EXTRACT(EPOCH FROM NOW())::BIGINT + ${TTL}
                                WHERE task_name = '${SAFE_TASK}'
                                AND locked_by = '${NODE_ID}'
                                AND expires_at >= EXTRACT(EPOCH FROM NOW())::BIGINT
                                RETURNING 1
                        )
                        SELECT COUNT(*) FROM updated;"
                } | "${PG_CONN}" 2>/dev/null | /usr/bin/tr -d ' ' | /bin/grep -x '1'`"
        [ "${RENEWED}" = "1" ] && exit 0 || exit 1
        ;;
release)
        {
                /usr/bin/printf '\\c adt_ops\n'
                /bin/echo "DELETE FROM adt_task_locks WHERE task_name = '${SAFE_TASK}' AND locked_by = '${NODE_ID}';"
        } | "${PG_CONN}" >/dev/null 2>&1
exit 0
;;
*)
        /bin/echo "Unknown action: ${ACTION}" >&2
        exit 2
        ;;
esac
else
        MYSQL_CONN="${REMOTE_UTILS}/ConnectToRemoteMySQL.sh"

        case "${ACTION}" in
                acquire)
                        WON="`/bin/echo "
                        INSERT INTO adt_ops.adt_task_locks (task_name, locked_by, acquired_at, expires_at)
                        VALUES ('${SAFE_TASK}', '${NODE_ID}', UNIX_TIMESTAMP(), UNIX_TIMESTAMP() + ${TTL})
                        ON DUPLICATE KEY UPDATE
                        locked_by   = IF(expires_at < UNIX_TIMESTAMP(), VALUES(locked_by), locked_by),
                        acquired_at = IF(expires_at < UNIX_TIMESTAMP(), VALUES(acquired_at), acquired_at),
                        expires_at  = IF(expires_at < UNIX_TIMESTAMP(), VALUES(expires_at), expires_at);
                        SELECT IF(ROW_COUNT() > 0, 1, 0);" | "${MYSQL_CONN}" 2>/dev/null | /usr/bin/tr -d ' |+-' | /bin/grep -x '1'`"
                        [ "${WON}" = "1" ] && exit 0 || exit 1
                        ;;
                renew)
                        RENEWED="`/bin/echo "
                        UPDATE adt_ops.adt_task_locks
                        SET expires_at = UNIX_TIMESTAMP() + ${TTL}
                        WHERE task_name = '${SAFE_TASK}'
                        AND locked_by = '${NODE_ID}'
                        AND expires_at >= UNIX_TIMESTAMP();
                        SELECT COUNT(*) FROM adt_ops.adt_task_locks
                        WHERE task_name = '${SAFE_TASK}'
                        AND locked_by = '${NODE_ID}'
                        AND expires_at >= UNIX_TIMESTAMP();" | "${MYSQL_CONN}" 2>/dev/null | /usr/bin/tr -d ' |+-' | /bin/grep -x '1'`"
                        [ "${RENEWED}" = "1" ] && exit 0 || exit 1
                        ;;
                release)
                        /bin/echo "DELETE FROM adt_ops.adt_task_locks WHERE task_name = '${SAFE_TASK}' AND locked_by = '${NODE_ID}';" | "${MYSQL_CONN}" >/dev/null 2>&1
                        exit 0
                        ;;
                *)
                        /bin/echo "Unknown action: ${ACTION}" >&2
                        exit 2
                        ;;
        esac
fi
