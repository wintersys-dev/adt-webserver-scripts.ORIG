#!/bin/sh
TOOLKIT_ROOT="$(/bin/cat /home/homedir.dat 2>/dev/null || /bin/cat /home/buildhome.dat)" || exit 1
sync_driver="$("${TOOLKIT_ROOT}/utilities/config/ExtractConfigValue.sh" 'FILESYSTEM_DELTA_DRIVER' 2>/dev/null || /bin/echo "db")"

case "${sync_driver}" in
        s3|S3)
                exec "${TOOLKIT_ROOT}/services/datastore/filesystem-deltas/SyncFilesystemDeltasViaS3.sh" "$@" ;;
        db|DB|datastore)
                exec "${TOOLKIT_ROOT}/services/datastore/filesystem-deltas/SyncFileSystemDeltasViaDatastore.sh" "$@" ;;
        *)
                /bin/echo "Error: Unknown FILESYSTEM_DELTA_DRIVER '${sync_driver}'" >&2
                exit 1 ;;
esac
