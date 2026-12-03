#!/bin/sh
#: Name:        SyncFilesystemDeltasViaDB.sh
#: Purpose:     Captures local webroot deltas via rsync, uploads archives to S3,
#:              indexes them atomically in adt_ops by hostname with SHA-256 verification,
#:              and replays peer deltas.
#: Consistency: Eventual convergence via strict DB index ordering (last-published-wins
#:              on concurrent edits; intended for controlled deployment windows).
#: Author:      Peter Winter
#: Date:        03/12/2026
#: Version:     1.1
#:
#: Usage:       SyncFilesystemDeltasViaDB.sh <sync|housekeep|reset> "<webroot_dir>" [bucket_type]
#:              SyncFilesystemDeltasViaDB.sh [-h|--help]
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

if [ ! -r /home/homedir.dat ]
then
        /bin/echo "Error: /home/homedir.dat missing" >&2
        exit 1
fi

HOME="$(/bin/cat /home/homedir.dat)"
export HOME

operation_mode="${1}"
webroot_dir="${2%/}"
bucket_type="${3:-webroot-sync}"

if [ -z "${operation_mode}" ] || [ -z "${webroot_dir}" ]
then
        /bin/echo "Usage: $0 <sync|housekeep|reset> <webroot_dir> [bucket_type]" >&2
        exit 1
fi

shadow_webroot_dir="${webroot_dir}1"
local_hostname="$(/bin/hostname)"
datastore_ops_dir="${HOME}/services/datastore/operations"
extract_config_script="${HOME}/utilities/config/ExtractConfigValue.sh"
task_lock_script="${HOME}/utilities/remote/ManageTaskLock.sh"
enforce_perms_script="${HOME}/security/EnforcePermissions.sh"

sync_runtime_dir="${HOME}/runtime/filesystem_sync/${bucket_type}"
outgoing_staging_dir="${sync_runtime_dir}/outgoing"
incoming_staging_dir="${sync_runtime_dir}/incoming"
last_applied_id_file="${sync_runtime_dir}/.last_applied_id"
install_verified_marker="${sync_runtime_dir}/.installed_ok"
/bin/mkdir -p "${outgoing_staging_dir}" "${incoming_staging_dir}"

compute_sha256() {
        /usr/bin/sha256sum "${1}" | /usr/bin/awk '{print $1}'
}

if [ ! -f "${install_verified_marker}" ]
then
        install_flag_exists="$("${datastore_ops_dir}/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")"
        [ -z "${install_flag_exists}" ] && exit 0
        /bin/touch "${install_verified_marker}"
fi

database_install_type="$("${extract_config_script}" 'DATABASE_INSTALLATION_TYPE' 2>/dev/null || true)"
dbaas_install_type="$("${extract_config_script}" 'DATABASE_DBaaS_INSTALLATION_TYPE' 2>/dev/null || true)"
database_engine="mysql"
case "${database_install_type}:${dbaas_install_type}" in
        *Postgres*|*postgres*) database_engine="postgres" ;;
esac

execute_ops_sql() {
        sql_query="${1}"
        if [ "${database_engine}" = "postgres" ]
        then
                "${HOME}/utilities/remote/ConnectToRemotePostgres.sh" "${sql_query}"
        else
                "${HOME}/utilities/remote/ConnectToRemoteMySQL.sh" "${sql_query}"
        fi
}
# Reset mode: purge all S3 objects, database index rows, shadow tree, and local state for a clean redeploy
if [ "${operation_mode}" = "reset" ]
then
        reset_lock_name="fs-idx-reset-${bucket_type}"
        if "${task_lock_script}" acquire "${reset_lock_name}" 120
        then
                bucket_specifier="$(/bin/echo "${webroot_dir}" | /bin/sed 's:/:-:g')"
                "${datastore_ops_dir}/MountDatastore.sh" "${bucket_type}" "distributed" "${bucket_specifier}" >/dev/null 2>&1 || true

                bucket_s3_files="$("${datastore_ops_dir}/ListFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}" "${webroot_dir}" 2>/dev/null || true)"
                for obj_name in ${bucket_s3_files}
                do
                        [ -n "${obj_name}" ] && "${datastore_ops_dir}/DeleteFromDatastore.sh" \
                                "${bucket_type}" "filesystem-sync/${bucket_type}/${obj_name}" \
                                "distributed" "${webroot_dir}" || true
                done

                execute_ops_sql "DELETE FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}';" >/dev/null || true

                /bin/rm -rf "${shadow_webroot_dir}" \
                        "${last_applied_id_file}" \
                        "${sync_runtime_dir}/.bucket_mounted" \
                        "${outgoing_staging_dir}/"* \
                        "${incoming_staging_dir}/"* \
                        "${sync_runtime_dir}/.pending_rows."*

                "${task_lock_script}" release "${reset_lock_name}" || true
        fi
        exit 0
fi

# Housekeeping mode: prune deltas older than 2 months (60 days = 5184000 seconds) and clean orphaned staging files
if [ "${operation_mode}" = "housekeep" ]
then
        housekeep_lock_name="fs-idx-housekeep-${bucket_type}"
        if "${task_lock_script}" acquire "${housekeep_lock_name}" 120
        then
                retention_cutoff_epoch="$(( $(/usr/bin/date +%s) - 5184000 ))"
                sel_sql="SELECT s3_key FROM adt_ops.adt_filesystem_delta_index"
                sel_sql="${sel_sql} WHERE bucket_type='${bucket_type}'"
                sel_sql="${sel_sql} AND created_epoch < ${retention_cutoff_epoch};"
                expired_s3_keys="$(execute_ops_sql "${sel_sql}" || true)"
                for expired_key in ${expired_s3_keys}
                do
                        if [ -n "${expired_key}" ]
                        then
                                "${datastore_ops_dir}/DeleteFromDatastore.sh" \
                                        "${bucket_type}" "${expired_key}" \
                                        "distributed" "${webroot_dir}" || true
                        fi
                done
                del_sql="DELETE FROM adt_ops.adt_filesystem_delta_index"
                del_sql="${del_sql} WHERE bucket_type='${bucket_type}'"
                del_sql="${del_sql} AND created_epoch < ${retention_cutoff_epoch};"
                execute_ops_sql "${del_sql}" >/dev/null || true

                /usr/bin/find "${outgoing_staging_dir}" "${incoming_staging_dir}" -type f -mmin +60 -delete 2>/dev/null || true
                "${task_lock_script}" release "${housekeep_lock_name}" || true
        fi
        exit 0
fi

[ ! -f "${HOME}/runtime/WEBSERVER_READY" ] && exit 0

node_sync_lock_name="fs-idx-sync-${local_hostname}-${bucket_type}"
"${task_lock_script}" acquire "${node_sync_lock_name}" 180 || exit 0
trap '"${task_lock_script}" release "${node_sync_lock_name}" || true' EXIT INT TERM

bucket_mounted_marker="${sync_runtime_dir}/.bucket_mounted"
if [ ! -f "${bucket_mounted_marker}" ]
then
        bucket_specifier="$(/bin/echo "${webroot_dir}" | /bin/sed 's:/:-:g')"
        if ! "${datastore_ops_dir}/ListFromDatastore.sh" \
                "${bucket_type}" "" "${webroot_dir}" >/dev/null 2>&1
        then
                "${datastore_ops_dir}/MountDatastore.sh" \
                        "${bucket_type}" "distributed" "${bucket_specifier}"
        fi
        /bin/touch "${bucket_mounted_marker}"
fi

# Build shared rsync exclusion list for Step 1 and Step 2
rsync_exclude_list="${outgoing_staging_dir}/.excludes.$$"
: > "${rsync_exclude_list}"
[ -f "${outgoing_staging_dir}/exclusion_list.dat" ] && /bin/cat "${outgoing_staging_dir}/exclusion_list.dat" >> "${rsync_exclude_list}"

mounted_directories="$("${extract_config_script}" 'DIRECTORIES_TO_MOUNT' 2>/dev/null | /usr/bin/tr ':' ' ' || true)"
for mounted_path in ${mounted_directories}
do
        [ -z "${mounted_path}" ] && continue
        relative_mount_path="${mounted_path#${webroot_dir}/}"
        relative_mount_path="${relative_mount_path#/}"
        relative_mount_path="${relative_mount_path%/}"
        [ -n "${relative_mount_path}" ] && /bin/echo "/${relative_mount_path}/" >> "${rsync_exclude_list}"
done

# STEP 1: Download, verify SHA-256, and replay ordered peer deltas with id > last_applied_delta_id
last_applied_delta_id="0"
[ -f "${last_applied_id_file}" ] && last_applied_delta_id="$(/bin/cat "${last_applied_id_file}" 2>/dev/null || /bin/echo "0")"
case "${last_applied_delta_id}" in ''|*[!0-9]*) last_applied_delta_id="0" ;; esac


max_db_id="$(execute_ops_sql "SELECT COALESCE(MAX(id), 0) FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}';" 2>/dev/null | /usr/bin/tr -d '[:space:]')"
case "${max_db_id}" in ''|*[!0-9]*) max_db_id="${last_applied_delta_id}" ;; esac
if [ "${max_db_id}" -lt "${last_applied_delta_id}" ]
then
        last_applied_delta_id="0"
        /bin/echo "0" > "${last_applied_id_file}"
fi

pending_deltas_file="${sync_runtime_dir}/.pending_rows.$$"
pend_sql="SELECT id, source_node, op_type, s3_key, COALESCE(sha256, '') FROM adt_ops.adt_filesystem_delta_index"
pend_sql="${pend_sql} WHERE bucket_type='${bucket_type}' AND id > ${last_applied_delta_id} ORDER BY id ASC;"
execute_ops_sql "${pend_sql}" > "${pending_deltas_file}"

if [ -s "${pending_deltas_file}" ]
then
        peer_delta_applied="0"
        tab_delimiter="$(/usr/bin/printf '\t')"
        while IFS="${tab_delimiter}" read -r delta_id origin_hostname delta_op_type datastore_key expected_sha256
        do
                [ -z "${delta_id}" ] && continue
                if [ "${origin_hostname}" != "${local_hostname}" ]
                then
                        downloaded_package="${incoming_staging_dir}/$(/usr/bin/basename "${datastore_key}")"
                        /bin/rm -f "${downloaded_package}"
                        "${datastore_ops_dir}/GetFromDatastore.sh" "${bucket_type}" \
                                "${datastore_key}" "${incoming_staging_dir}" "${webroot_dir}"
                        if [ ! -f "${downloaded_package}" ]
                        then
                                /bin/rm -f "${rsync_exclude_list}" "${pending_deltas_file}"
                                exit 1
                        fi

                        # Verify SHA-256 integrity before applying any filesystem changes
                        if [ -n "${expected_sha256}" ] && [ "${expected_sha256}" != "NULL" ]
                        then
                                actual_sha256="$(compute_sha256 "${downloaded_package}")"
                                if [ "${actual_sha256}" != "${expected_sha256}" ]
                                then
                                        /bin/echo "Error: SHA-256 mismatch for delta ${delta_id} (${datastore_key}): expected ${expected_sha256}, got ${actual_sha256}" >&2
                                        /bin/rm -f "${downloaded_package}" "${rsync_exclude_list}" "${pending_deltas_file}"
                                        exit 1
                                fi
                        fi

                        if [ "${delta_op_type}" = "DEL" ]
                        then
                                while IFS= read -r deleted_target
                                do
                                        [ -z "${deleted_target}" ] && continue
                                        case "${deleted_target}" in
                                                DIR:*)
                                                        target_dir_path="${deleted_target#DIR:}"
                                                        target_dir_path="${target_dir_path%/}"
                                                        relative_dir_path="${target_dir_path#${webroot_dir}/}"
                                                        case "${target_dir_path}" in
                                                                "${webroot_dir}"/*)
                                                                        if [ -d "${target_dir_path}" ] && [ ! -L "${target_dir_path}" ]
                                                                        then
                                                                                /bin/rm -rf "${target_dir_path}" || { /bin/rm -f "${downloaded_package}" "${rsync_exclude_list}" "${pending_deltas_file}"; exit 1; }
                                                                        fi
                                                                        if [ -d "${shadow_webroot_dir}/${relative_dir_path}" ]
                                                                        then
                                                                                /bin/rm -rf "${shadow_webroot_dir}/${relative_dir_path}" || { /bin/rm -f "${downloaded_package}" "${rsync_exclude_list}" "${pending_deltas_file}"; exit 1; }
                                                                        fi
                                                                        ;;
                                                        esac
                                                        ;;
                                                "${webroot_dir}"/*)
                                                        relative_file_path="${deleted_target#${webroot_dir}/}"
                                                        if [ -L "${deleted_target}" ] || [ -f "${deleted_target}" ]
                                                        then
                                                                /bin/rm -f "${deleted_target}" "${shadow_webroot_dir}/${relative_file_path}" || { /bin/rm -f "${downloaded_package}" "${rsync_exclude_list}" "${pending_deltas_file}"; exit 1; }
                                                        fi
                                                        ;;
                                        esac
                                done < "${downloaded_package}"
                                /usr/bin/find "${webroot_dir}" "${shadow_webroot_dir}" \
                                        -mindepth 1 -type d -empty -delete 2>/dev/null || true
                        elif [ "${delta_op_type}" = "ADD" ]
                        then
                                if ! /usr/bin/tar -xzf "${downloaded_package}" -C / \
                                        --no-same-owner --owner=www-data --group=www-data
                                then
                                        /bin/rm -f "${downloaded_package}" "${rsync_exclude_list}" "${pending_deltas_file}"
                                        exit 1
                                fi
                                if [ -d "${shadow_webroot_dir}" ]
                                then
                                        if ! /usr/bin/rsync -a --exclude-from="${rsync_exclude_list}" \
                                                "${webroot_dir}/" "${shadow_webroot_dir}/"
                                        then
                                                /bin/rm -f "${downloaded_package}" "${rsync_exclude_list}" "${pending_deltas_file}"
                                                exit 1
                                        fi
                                fi
                        else
                                /bin/rm -f "${downloaded_package}" "${rsync_exclude_list}" "${pending_deltas_file}"
                                exit 1
                        fi
                        /bin/rm -f "${downloaded_package}"
                        peer_delta_applied="1"
                fi
                # Advance checkpoint only after confirmed verification and application
                /bin/echo "${delta_id}" > "${last_applied_id_file}"
        done < "${pending_deltas_file}"

        if [ "${peer_delta_applied}" = "1" ] && [ -x "${enforce_perms_script}" ]
        then
                "${enforce_perms_script}" "webroot-only"
        fi
fi
/bin/rm -f "${pending_deltas_file}"

# STEP 2: Diff local webroot against shadow tree, hash & publish delta, and commit shadow update
if [ ! -d "${shadow_webroot_dir}" ]
then
        /bin/mkdir -p "${shadow_webroot_dir}"
        /usr/bin/rsync -a --exclude-from="${rsync_exclude_list}" "${webroot_dir}/" "${shadow_webroot_dir}/"
        /bin/rm -f "${rsync_exclude_list}"
        exit 0
fi

current_epoch="$(/usr/bin/date +%s)"
random_suffix="$(/usr/bin/shuf -i1000-9999 -n1)"
staged_add_rel_list="${outgoing_staging_dir}/add.${local_hostname}.${current_epoch}.${random_suffix}.rel"
staged_add_tar_list="${outgoing_staging_dir}/add.${local_hostname}.${current_epoch}.${random_suffix}.list"
staged_add_archive="${outgoing_staging_dir}/add.${local_hostname}.${current_epoch}.${random_suffix}.tar.gz"
staged_del_rel_list="${outgoing_staging_dir}/del.${local_hostname}.${current_epoch}.${random_suffix}.rel"
staged_del_manifest="${outgoing_staging_dir}/del.${local_hostname}.${current_epoch}.${random_suffix}.log"
: > "${staged_add_rel_list}"
: > "${staged_add_tar_list}"
: > "${staged_del_rel_list}"
: > "${staged_del_manifest}"

/usr/bin/rsync -rli --checksum --dry-run \
        --exclude-from="${rsync_exclude_list}" \
        "${webroot_dir}/" "${shadow_webroot_dir}/" | \
        /usr/bin/awk '/^(>f|>L|cL|cd)/ { $1=""; sub(/^ /, ""); print }' | \
        while IFS= read -r relative_item_path
        do
                relative_item_path="${relative_item_path%/}"
                [ -z "${relative_item_path}" ] && continue
                live_item_path="${webroot_dir}/${relative_item_path}"

                if [ -L "${live_item_path}" ] || [ -f "${live_item_path}" ] || [ -d "${live_item_path}" ]
                then
                        /bin/echo "${relative_item_path}" >> "${staged_add_rel_list}"
                        /bin/echo "${live_item_path}" >> "${staged_add_tar_list}"
                fi
        done

# Stage deleted items safely via rsync -rli --dry-run --delete (collapsing subpaths under deleted directories)
/usr/bin/rsync -rli --dry-run --delete \
        --exclude-from="${rsync_exclude_list}" \
        "${webroot_dir}/" "${shadow_webroot_dir}/" | \
        /usr/bin/awk '/^\*deleting / { sub(/^\*deleting   */, ""); sub(/\/$/, ""); if ($0 != "") print }' | \
        /usr/bin/sort | \
        /usr/bin/awk '
NR == 1 { prev = $0; print; next }
index($0, prev "/") != 1 { prev = $0; print }
' | \
        while IFS= read -r relative_item_path
        do
                live_item_path="${webroot_dir}/${relative_item_path}"
                shadow_item_path="${shadow_webroot_dir}/${relative_item_path}"

                /bin/echo "${relative_item_path}" >> "${staged_del_rel_list}"
                if [ -d "${shadow_item_path}" ] && [ ! -L "${shadow_item_path}" ]
                then
                        /bin/echo "DIR:${live_item_path}" >> "${staged_del_manifest}"
                else
                        /bin/echo "${live_item_path}" >> "${staged_del_manifest}"
                fi
        done
/bin/rm -f "${rsync_exclude_list}"

if [ -s "${staged_del_manifest}" ]
then
        del_sha256="$(compute_sha256 "${staged_del_manifest}")"
        datastore_del_key="filesystem-sync/${bucket_type}/$(/usr/bin/basename "${staged_del_manifest}")"
        insert_del_sql="INSERT INTO adt_ops.adt_filesystem_delta_index"
        insert_del_sql="${insert_del_sql} (bucket_type, source_node, op_type, s3_key, sha256, created_epoch)"
        insert_del_sql="${insert_del_sql} VALUES ('${bucket_type}', '${local_hostname}', 'DEL', '${datastore_del_key}', '${del_sha256}', ${current_epoch});"

        if [ -n "${del_sha256}" ] && \
           "${datastore_ops_dir}/PutToDatastore.sh" "${bucket_type}" "${staged_del_manifest}" \
                "filesystem-sync/${bucket_type}/" "distributed" "no" "${webroot_dir}"
        then
                if execute_ops_sql "${insert_del_sql}" >/dev/null
                then
                        while IFS= read -r relative_item_path
                        do
                                [ -z "${relative_item_path}" ] && continue
                                shadow_item_path="${shadow_webroot_dir}/${relative_item_path}"
                                if [ -d "${shadow_item_path}" ] && [ ! -L "${shadow_item_path}" ]
                                then
                                        /bin/rm -rf "${shadow_item_path}"
                                else
                                        /bin/rm -f "${shadow_item_path}"
                                fi
                        done < "${staged_del_rel_list}"
                else
                        # Roll back unindexed S3 upload if DB commit failed
                        "${datastore_ops_dir}/DeleteFromDatastore.sh" "${bucket_type}" "${datastore_del_key}" "distributed" "${webroot_dir}" >/dev/null 2>&1 || true
                fi
        fi
fi

if [ -s "${staged_add_tar_list}" ]
then
        if /usr/bin/tar --no-recursion --ignore-failed-read -czf "${staged_add_archive}" -T "${staged_add_tar_list}" 2>/dev/null && [ -s "${staged_add_archive}" ]
        then
                add_sha256="$(compute_sha256 "${staged_add_archive}")"
                datastore_add_key="filesystem-sync/${bucket_type}/$(/usr/bin/basename "${staged_add_archive}")"
                insert_add_sql="INSERT INTO adt_ops.adt_filesystem_delta_index"
                insert_add_sql="${insert_add_sql} (bucket_type, source_node, op_type, s3_key, sha256, created_epoch)"
                insert_add_sql="${insert_add_sql} VALUES ('${bucket_type}', '${local_hostname}', 'ADD', '${datastore_add_key}', '${add_sha256}', ${current_epoch});"

                if [ -n "${add_sha256}" ] && \
                   "${datastore_ops_dir}/PutToDatastore.sh" "${bucket_type}" "${staged_add_archive}" \
                        "filesystem-sync/${bucket_type}/" "distributed" "no" "${webroot_dir}"
                then
                        if execute_ops_sql "${insert_add_sql}" >/dev/null
                        then
                                /usr/bin/rsync -a --ignore-missing-args --files-from="${staged_add_rel_list}" "${webroot_dir}/" "${shadow_webroot_dir}/"
                        else
                                # Roll back unindexed S3 upload if DB commit failed
                                "${datastore_ops_dir}/DeleteFromDatastore.sh" "${bucket_type}" "${datastore_add_key}" "distributed" "${webroot_dir}" >/dev/null 2>&1 || true
                        fi
                fi
        fi
fi

/bin/rm -f "${staged_add_rel_list}" "${staged_add_tar_list}" "${staged_add_archive}" "${staged_del_rel_list}" "${staged_del_manifest}"

exit 0
