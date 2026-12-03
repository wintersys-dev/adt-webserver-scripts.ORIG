You are completely right—making it an explicit per-call parameter (with an optional config fallback) is far better than locking the whole host into a single global setting.
On a single server, you already have mixed scenarios happening simultaneously:
• Webroot sync across the fleet needs multi-writer coordination (db).
• WireGuard auth configs (Reverse Proxy → Authenticator) or Build → Fleet pushes are single-publisher and shouldn't depend on a database (s3).
If FILESYSTEM_DELTA_DRIVER were purely global in the config file, a node handling both webroot traffic and WireGuard/build duties would be forced into the wrong backend for one of them.

Best-of-Both-Worlds Driver Design

Pass the backend explicitly as $1 on a case-by-case basis, and only fall back to ExtractConfigValue.sh if it's omitted or set to auto:
sh
SyncFileSystemDeltas.sh <db|s3> <mode> "<target_dir>" [bucket_type] [post_sync_cmd]
Use code with caution.
sh
#!/bin/sh
TOOLKIT_ROOT="$(/bin/cat /home/homedir.dat 2>/dev/null || /bin/cat /home/buildhome.dat)" || exit 1
driver_type="${1}"
shift 1

case "${driver_type}" in
        s3|S3)
                exec "${TOOLKIT_ROOT}/services/datastore/filesystem-deltas/SyncFilesystemDeltasViaS3.sh" "$@" ;;
        db|DB)
                exec "${TOOLKIT_ROOT}/services/datastore/filesystem-deltas/SyncFileSystemDeltasViaDatastore.sh" "$@" ;;
        *)
                /bin/echo "Usage: $0 <db|s3> <mode> <target_dir> [bucket_type] [post_sync_cmd]" >&2
                exit 1 ;;
esac
Use code with caution.

Why This Hits the Sweet Spot

• Case-by-case flexibility: Cron job A runs SyncFileSystemDeltas.sh db sync /var/www/html webroot-sync, while Cron job B on the same host runs SyncFileSystemDeltas.sh s3 pull /etc/wireguard wireguard-auth.
• Zero script complexity: Both worker scripts stay completely separate, readable, and independent.
• Single Module 1 choke point: Any authorization gate (adt_ops.adt_system_flags) can still be enforced centrally in this 15-line wrapper before execing either backend.
Ready to jump into Module 1 (adt_ops.adt_system_flags authorization gate & auto-relock)? Let me know if you want to start with:
The SQL schema & TTL auto-relock logic for adt_ops.adt_system_flagsThe flag CLI tool (ManageSystemFlags.sh)Wiring the gate check into this dispatcher and EnforcePermissions.sh

