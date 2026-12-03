#!/bin/sh
#: Name:        SyncFilesystemDeltasViaDB.sh
#: Purpose:     Captures local webroot deltas via rsync, uploads archives to S3,
#:              indexes them in adt_ops with SHA-256 verification, and replays peer deltas.
#: Author:      Peter Winter
#: Date:        03/12/2026
#: Version:     1.0
#: Usage:       SyncFilesystemDeltasViaDB.sh <sync|housekeep|reset> "<webroot_dir>" [bucket_type] [retention_days]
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

operation_mode="${1}"
webroot_dir="${2%/}"
bucket_type="${3:-webroot-sync}"
retention_days="${4:-60}"
case "${retention_days}" in ''|*[!0-9]*|0) retention_days="60" ;; esac
[ -z "${operation_mode}" ] || [ -z "${webroot_dir}" ] && { /bin/echo "Usage: $0 <sync|housekeep|reset> <webroot_dir> [bucket_type] [retention_days]" >&2; exit 1; }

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

compute_sha256() { /usr/bin/sha256sum "${1}" | /usr/bin/awk '{print $1}'; }

if [ ! -f "${install_verified_marker}" ]
then
        [ -z "$("${datastore_ops_dir}/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")" ] && exit 0
        /bin/touch "${install_verified_marker}"
fi

db_types="$("${extract_config_script}" 'DATABASE_INSTALLATION_TYPE' 2>/dev/null):$("${extract_config_script}" 'DATABASE_DBaaS_INSTALLATION_TYPE' 2>/dev/null)"
case "${db_types}" in
        *Postgres*|*postgres*) execute_ops_sql() { "${HOME}/utilities/remote/ConnectToRemotePostgres.sh" "${1}"; } ;;
        *)                     execute_ops_sql() { "${HOME}/utilities/remote/ConnectToRemoteMySQL.sh" "${1}"; } ;;
esac

mount_bucket() {
        [ -f "${sync_runtime_dir}/.bucket_mounted" ] && return 0
        bucket_specifier="$(/bin/echo "${webroot_dir}" | /bin/sed 's:/:-:g')"
        "${datastore_ops_dir}/ListFromDatastore.sh" "${bucket_type}" "" "${webroot_dir}" >/dev/null 2>&1 || \
                "${datastore_ops_dir}/MountDatastore.sh" "${bucket_type}" "distributed" "${bucket_specifier}" || return 1
        /bin/touch "${sync_runtime_dir}/.bucket_mounted"
}

if [ "${operation_mode}" = "reset" ]
then
        "${task_lock_script}" acquire "fs-idx-reset-${bucket_type}" 120 || exit 0
        mount_bucket || true
        for obj_name in $("${datastore_ops_dir}/ListFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}" "${webroot_dir}" 2>/dev/null)
        do
                [ -n "${obj_name}" ] && "${datastore_ops_dir}/DeleteFromDatastore.sh" "${bucket_type}" "filesystem-sync/${bucket_type}/${obj_name}" "distributed" "${webroot_dir}" || true
        done
        execute_ops_sql "DELETE FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}';" >/dev/null || true
        /bin/rm -rf "${shadow_webroot_dir}" "${last_applied_id_file}" "${sync_runtime_dir}/.bucket_mounted" "${outgoing_staging_dir}/"* "${incoming_staging_dir}/"* "${sync_runtime_dir}/.pending_rows."*
        "${task_lock_script}" release "fs-idx-reset-${bucket_type}" || true
        exit 0
fi

if [ "${operation_mode}" = "housekeep" ]
then
        "${task_lock_script}" acquire "fs-idx-housekeep-${bucket_type}" 120 || exit 0
        cutoff_epoch="$(( $(/usr/bin/date +%s) - (retention_days * 86400) ))"
        for expired_key in $(execute_ops_sql "SELECT s3_key FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}' AND created_epoch < ${cutoff_epoch};" || true)
        do
                [ -n "${expired_key}" ] && "${datastore_ops_dir}/DeleteFromDatastore.sh" "${bucket_type}" "${expired_key}" "distributed" "${webroot_dir}" || true
        done
        execute_ops_sql "DELETE FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}' AND created_epoch < ${cutoff_epoch};" >/dev/null || true
        /usr/bin/find "${outgoing_staging_dir}" "${incoming_staging_dir}" -type f -mmin +60 -delete 2>/dev/null || true
        "${task_lock_script}" release "fs-idx-housekeep-${bucket_type}" || true
        exit 0
fi

[ ! -f "${HOME}/runtime/WEBSERVER_READY" ] && exit 0

exec 9>"${sync_runtime_dir}/.sync.lock"
/usr/bin/flock -n 9 || exit 0

rsync_exclude_list="${outgoing_staging_dir}/.excludes.$$"
pending_deltas_file="${sync_runtime_dir}/.pending_rows.$$"
peer_tar_list="${incoming_staging_dir}/.tar_items.$$"
downloaded_package=""
staged_prefix=""
trap '/bin/rm -f "${rsync_exclude_list}" "${pending_deltas_file}" "${peer_tar_list}" "${downloaded_package}" ${staged_prefix:+"${staged_prefix}"*}' EXIT INT TERM

mount_bucket || exit 1

: > "${rsync_exclude_list}"
[ -f "${outgoing_staging_dir}/exclusion_list.dat" ] && /bin/cat "${outgoing_staging_dir}/exclusion_list.dat" >> "${rsync_exclude_list}"
for mounted_path in $("${extract_config_script}" 'DIRECTORIES_TO_MOUNT' 2>/dev/null | /usr/bin/tr ':' ' ')
do
        rel_mount="${mounted_path#${webroot_dir}/}"; rel_mount="${rel_mount#/}"; rel_mount="${rel_mount%/}"
        [ -n "${rel_mount}" ] && /bin/echo "/${rel_mount}/" >> "${rsync_exclude_list}"
done

# STEP 1: Replay ordered peer deltas
last_applied_delta_id="0"
[ -f "${last_applied_id_file}" ] && last_applied_delta_id="$(/bin/cat "${last_applied_id_file}" 2>/dev/null || /bin/echo "0")"
case "${last_applied_delta_id}" in ''|*[!0-9]*) last_applied_delta_id="0" ;; esac

max_db_id="$(execute_ops_sql "SELECT COALESCE(MAX(id), 0) FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}';" 2>/dev/null | /usr/bin/tr -d '[:space:]')"
case "${max_db_id}" in ''|*[!0-9]*) max_db_id="${last_applied_delta_id}" ;; esac
[ "${max_db_id}" -lt "${last_applied_delta_id}" ] && { last_applied_delta_id="0"; /bin/echo "0" > "${last_applied_id_file}"; }

execute_ops_sql "SELECT id, source_node, op_type, s3_key, COALESCE(sha256, '') FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}' AND id > ${last_applied_delta_id} ORDER BY id ASC;" > "${pending_deltas_file}"

if [ -s "${pending_deltas_file}" ]
then
        peer_delta_applied="0"
        tab_delimiter="$(/usr/bin/printf '\t')"

        force_replay_self="0"
        if [ -f "${sync_runtime_dir}/.reinstalled" ]
        then
                force_replay_self="1"
        fi

        while IFS="${tab_delimiter}" read -r delta_id origin_hostname delta_op_type datastore_key expected_sha256
        do
                [ -z "${delta_id}" ] && continue
                if [ "${origin_hostname}" != "${local_hostname}" ] || [ "${force_replay_self}" = "1" ]
                then
                        downloaded_package="${incoming_staging_dir}/$(/usr/bin/basename "${datastore_key}")"
                        /bin/rm -f "${downloaded_package}"
                        "${datastore_ops_dir}/GetFromDatastore.sh" "${bucket_type}" "${datastore_key}" "${incoming_staging_dir}" "${webroot_dir}"
                        [ ! -f "${downloaded_package}" ] && exit 1

                        if [ -n "${expected_sha256}" ] && [ "${expected_sha256}" != "NULL" ] && [ "$(compute_sha256 "${downloaded_package}")" != "${expected_sha256}" ]
                        then
                                /bin/echo "Error: SHA-256 mismatch on delta ${delta_id}" >&2
                                exit 1
                        fi

                        if [ "${delta_op_type}" = "DEL" ]
                        then
                                while IFS= read -r deleted_target
                                do
                                        case "${deleted_target}" in
                                                DIR:"${webroot_dir}"/*)
                                                        d_path="${deleted_target#DIR:}"; d_path="${d_path%/}"
                                                        [ -d "${d_path}" ] && [ ! -L "${d_path}" ] && /bin/rm -rf "${d_path}"
                                                        [ -d "${shadow_webroot_dir}/${d_path#${webroot_dir}/}" ] && /bin/rm -rf "${shadow_webroot_dir}/${d_path#${webroot_dir}/}" ;;
                                                "${webroot_dir}"/*)
                                                        [ -L "${deleted_target}" ] || [ -f "${deleted_target}" ] && /bin/rm -f "${deleted_target}" "${shadow_webroot_dir}/${deleted_target#${webroot_dir}/}" ;;
                                        esac
                                done < "${downloaded_package}"
                                #        /usr/bin/find "${webroot_dir}" "${shadow_webroot_dir}" -mindepth 1 -type d -empty -delete 2>/dev/null || true
                        elif [ "${delta_op_type}" = "ADD" ]
                        then
                                /usr/bin/tar -xzf "${downloaded_package}" -C / --no-same-owner --owner=www-data --group=www-data || exit 1
                                if [ -d "${shadow_webroot_dir}" ]
                                then
                                        /usr/bin/tar -tzf "${downloaded_package}" | /bin/sed "s|^${webroot_dir#/}/||; s|^/||" > "${peer_tar_list}"
                                        [ -s "${peer_tar_list}" ] && /usr/bin/rsync -a --ignore-missing-args --exclude-from="${rsync_exclude_list}" --files-from="${peer_tar_list}" "${webroot_dir}/" "${shadow_webroot_dir}/"
                                fi
                        else
                                exit 1
                        fi
                        /bin/rm -f "${downloaded_package}"
                        peer_delta_applied="1"
                fi
                /bin/echo "${delta_id}" > "${last_applied_id_file}"
        done < "${pending_deltas_file}"

        /bin/rm -f "${sync_runtime_dir}/.reinstalled"

        [ "${peer_delta_applied}" = "1" ] && [ -x "${enforce_perms_script}" ] && "${enforce_perms_script}" "webroot-only"
fi

# STEP 2: Capture & publish local deltas
if [ ! -d "${shadow_webroot_dir}" ]
then
        /bin/mkdir -p "${shadow_webroot_dir}"
        /usr/bin/rsync -a --exclude-from="${rsync_exclude_list}" "${webroot_dir}/" "${shadow_webroot_dir}/"
        exit 0
fi

current_epoch="$(/usr/bin/date +%s)"
staged_prefix="${outgoing_staging_dir}/delta.${local_hostname}.${current_epoch}.$(/usr/bin/shuf -i1000-9999 -n1)"
staged_add_rel="${staged_prefix}.add.rel"
staged_add_tar="${staged_prefix}.add.tar.gz"
staged_del_log="${staged_prefix}.del.log"
: > "${staged_add_rel}"; : > "${staged_del_log}"

/usr/bin/rsync -rli --checksum --dry-run --exclude-from="${rsync_exclude_list}" "${webroot_dir}/" "${shadow_webroot_dir}/" | \
        /usr/bin/awk '/^(>f|>L|cL|cd)/ { sub(/^[^ ]+ /, ""); print }' | \
        while IFS= read -r rel_path
        do
                rel_path="${rel_path%/}"
                [ -n "${rel_path}" ] && { [ -L "${webroot_dir}/${rel_path}" ] || [ -f "${webroot_dir}/${rel_path}" ] || [ -d "${webroot_dir}/${rel_path}" ]; } && /bin/echo "${rel_path}" >> "${staged_add_rel}"
        done


        /usr/bin/rsync -rli --dry-run --delete --exclude-from="${rsync_exclude_list}" "${webroot_dir}/" "${shadow_webroot_dir}/" | \
                /usr/bin/awk '/^\*deleting / { sub(/^\*deleting   */, ""); sub(/\/$/, ""); if ($0 != "") print }' | /usr/bin/sort | \
                /usr/bin/awk 'NR == 1 { prev = $0 "/"; print; next } index($0, prev) != 1 { prev = $0 "/"; print }' | \
                while IFS= read -r rel_path
                do
                        if [ -d "${shadow_webroot_dir}/${rel_path}" ] && [ ! -L "${shadow_webroot_dir}/${rel_path}" ]
                        then
                                /bin/echo "DIR:${webroot_dir}/${rel_path}" >> "${staged_del_log}"
                        else
                                /bin/echo "${webroot_dir}/${rel_path}" >> "${staged_del_log}"
                        fi
                done

                publish_delta() {
                        op_type="${1}"; pkg_file="${2}"
                        pkg_sha="$(compute_sha256 "${pkg_file}")"
                        s3_key="filesystem-sync/${bucket_type}/$(/usr/bin/basename "${pkg_file}")"
                        [ -z "${pkg_sha}" ] && return 1
                        "${datastore_ops_dir}/PutToDatastore.sh" "${bucket_type}" "${pkg_file}" "filesystem-sync/${bucket_type}/" "distributed" "no" "${webroot_dir}" || return 1
                        if ! execute_ops_sql "INSERT INTO adt_ops.adt_filesystem_delta_index (bucket_type, source_node, op_type, s3_key, sha256, created_epoch) VALUES ('${bucket_type}', '${local_hostname}', '${op_type}', '${s3_key}', '${pkg_sha}', ${current_epoch});" >/dev/null
                        then
                                "${datastore_ops_dir}/DeleteFromDatastore.sh" "${bucket_type}" "${s3_key}" "distributed" "${webroot_dir}" >/dev/null 2>&1 || true
                                return 1
                        fi
                        return 0
                }

        if [ -s "${staged_del_log}" ] && publish_delta "DEL" "${staged_del_log}"
        then
                while IFS= read -r target_entry
                do
                        case "${target_entry}" in
                                DIR:*) /bin/rm -rf "${shadow_webroot_dir}/${target_entry#DIR:${webroot_dir}/}" ;;
                                *)     /bin/rm -f  "${shadow_webroot_dir}/${target_entry#${webroot_dir}/}" ;;
                        esac
                done < "${staged_del_log}"
        fi

        if [ -s "${staged_add_rel}" ]
        then
                /bin/sed "s|^|${webroot_dir}/|" "${staged_add_rel}" > "${staged_add_rel}.full"
                if /usr/bin/tar --no-recursion --ignore-failed-read -czf "${staged_add_tar}" -T "${staged_add_rel}.full" 2>/dev/null && [ -s "${staged_add_tar}" ]
                then
                        publish_delta "ADD" "${staged_add_tar}" && \
                                /usr/bin/rsync -a --ignore-missing-args --files-from="${staged_add_rel}" "${webroot_dir}/" "${shadow_webroot_dir}/"
                fi
        fi

        exit 0
