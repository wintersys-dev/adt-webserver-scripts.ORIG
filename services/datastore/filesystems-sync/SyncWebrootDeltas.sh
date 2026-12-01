#!/bin/sh
#: Name:        SyncWebrootDeltas.sh
#: Purpose:     Captures local webroot deltas via rsync, uploads archives to S3, indexes them atomically in adt_ops by node_id, and replays ordered peer deltas.
#: Author:      Peter Winter
#: Date:        01/12/2026
#: Version:     1.0
#:
#: Usage:       SyncWebrootDeltas.sh <sync|housekeep> "<target_directory>" [bucket_type]
#:              SyncWebrootDeltas.sh [-h|--help]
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
        export HOME
else
        /bin/echo "Error: /home/homedir.dat missing" >&2
        exit 1
fi

mode="${1}"
target_directory="${2%/}"
bucket_type="${3:-webroot-sync}"

if [ -z "${mode}" ] || [ -z "${target_directory}" ]
then
        /bin/echo "Usage: $0 <sync|housekeep> <target_directory> [bucket_type]" >&2
        exit 1
fi

datastore_ops="${HOME}/services/datastore/operations"
extract_val="${HOME}/utilities/config/ExtractConfigValue.sh"
lock_script="${HOME}/utilities/remote/ManageTaskLock.sh"
node_id="$(/bin/hostname)"

sync_dir="${HOME}/runtime/filesystem_sync/${bucket_type}"
out_dir="${sync_dir}/outgoing"
in_dir="${sync_dir}/incoming"
last_id_file="${sync_dir}/.last_applied_id"
installed_marker="${sync_dir}/.installed_ok"
/bin/mkdir -p "${out_dir}" "${in_dir}"

if [ ! -f "${installed_marker}" ]
then
        if [ -z "$("${datastore_ops}/ListFromDatastore.sh" "config" "INSTALLED_SUCCESSFULLY")" ]
        then
                exit 0
        fi
        /bin/touch "${installed_marker}"
fi

db_type="$("${extract_val}" 'DATABASE_INSTALLATION_TYPE' 2>/dev/null || true)"
dbaas_type="$("${extract_val}" 'DATABASE_DBaaS_INSTALLATION_TYPE' 2>/dev/null || true)"
db_engine="mysql"
case "${db_type}:${dbaas_type}" in
        *Postgres*|*postgres*) db_engine="postgres" ;;
esac

run_sql() {
        sql_stmt="${1}"
        if [ "${db_engine}" = "postgres" ]
        then
                "${HOME}/utilities/remote/ConnectToRemotePostgres.sh" "${sql_stmt}"
        else
                "${HOME}/utilities/remote/ConnectToRemoteMySQL.sh" "${sql_stmt}"
        fi
}

if [ "${mode}" = "housekeep" ]
then
        hk_lock="fs-idx-housekeep-${bucket_type}"
        if "${lock_script}" acquire "${hk_lock}" 120
        then
                cutoff="$(( $(/usr/bin/date +%s) - 604800 ))"
                old_keys="$(run_sql "SELECT s3_key FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}' AND created_epoch < ${cutoff};" || true)"
                for s3_k in ${old_keys}
                do
                        [ -n "${s3_k}" ] && "${datastore_ops}/DeleteFromDatastore.sh" "${bucket_type}" "${s3_k}" "distributed" "${target_directory}" || true
                done
                run_sql "DELETE FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}' AND created_epoch < ${cutoff};" >/dev/null || true
                "${lock_script}" release "${hk_lock}" || true
        fi
        exit 0
fi
node_lock="fs-idx-sync-${node_id}-${bucket_type}"
if ! "${lock_script}" acquire "${node_lock}" 180
then
        exit 0
fi
trap '"${lock_script}" release "${node_lock}" || true' EXIT INT TERM

bucket_marker="${sync_dir}/.bucket_mounted"
if [ ! -f "${bucket_marker}" ]
then
        bucket_specifier="$(/bin/echo "${target_directory}" | /bin/sed 's:/:-:g')"
        if ! "${datastore_ops}/ListFromDatastore.sh" "${bucket_type}" "" "${target_directory}" >/dev/null 2>&1
        then
                "${datastore_ops}/MountDatastore.sh" "${bucket_type}" "distributed" "${bucket_specifier}"
        fi
        /bin/touch "${bucket_marker}"
fi

# STEP 1: Pull and apply all peer deltas with id > last_applied_id in strict DB commit order
last_id="0"
[ -f "${last_id_file}" ] && last_id="$(/bin/cat "${last_id_file}" 2>/dev/null || /bin/echo "0")"
case "${last_id}" in ''|*[!0-9]*) last_id="0" ;; esac

rows_file="${sync_dir}/.pending_rows.$$"
run_sql "SELECT id, source_node, op_type, s3_key FROM adt_ops.adt_filesystem_delta_index WHERE bucket_type='${bucket_type}' AND id > ${last_id} ORDER BY id ASC;" > "${rows_file}"

if [ -s "${rows_file}" ]
then
        max_id="${last_id}"
        tab_char="$(/usr/bin/printf '\t')"
        while IFS="${tab_char}" read -r row_id src_node op_type s3_key
        do
                [ -z "${row_id}" ] && continue
                max_id="${row_id}"
                [ "${src_node}" = "${node_id}" ] && continue

                fname="$(/usr/bin/basename "${s3_key}")"
                local_pkg="${in_dir}/${fname}"
                "${datastore_ops}/GetFromDatastore.sh" "${bucket_type}" "${s3_key}" "${in_dir}" "${target_directory}"
                [ -f "${local_pkg}" ] || exit 1

                if [ "${op_type}" = "DEL" ]
                then
                        while IFS= read -r del_entry
                        do
                                [ -z "${del_entry}" ] && continue
                                case "${del_entry}" in
                                        DIR:*)
                                                del_dir="${del_entry#DIR:}"
                                                del_dir="${del_dir%/}"
                                                case "${del_dir}" in
                                                        "${target_directory}"/*)
                                                                [ -d "${del_dir}" ] && [ ! -L "${del_dir}" ] && /bin/rm -rf "${del_dir}"
                                                                [ -d "${target_directory}1/${del_dir#${target_directory}/}" ] && /bin/rm -rf "${target_directory}1/${del_dir#${target_directory}/}"
                                                                ;;
                                                esac
                                                ;;
                                        "${target_directory}"/*)
                                                if [ -L "${del_entry}" ] || [ -f "${del_entry}" ]
                                                then
                                                        /bin/rm -f "${del_entry}"
                                                        /bin/rm -f "${target_directory}1/${del_entry#${target_directory}/}"
                                                fi
                                                ;;
                                esac
                        done < "${local_pkg}"
                        /usr/bin/find "${target_directory}" -mindepth 1 -type d -empty -delete 2>/dev/null || true
                        /usr/bin/find "${target_directory}1" -mindepth 1 -type d -empty -delete 2>/dev/null || true
                elif [ "${op_type}" = "ADD" ]
                then
                        /usr/bin/tar -xzf "${local_pkg}" -C / --no-same-owner --owner=www-data --group=www-data
                        /usr/bin/tar -tzf "${local_pkg}" | while IFS= read -r rel_entry
                        do
                                rel_clean="${rel_entry#./}"
                                rel_clean="${rel_clean#/}"
                                rel_clean="${rel_clean%/}"
                                [ -z "${rel_clean}" ] && continue
                                abs_entry="/${rel_clean}"
                                [ "${abs_entry}" = "${target_directory}" ] || [ "${abs_entry}" = "${target_directory}1" ] && continue

                                if [ -L "${abs_entry}" ]
                                then
                                        /bin/chown -h www-data:www-data "${abs_entry}"
                                elif [ -d "${abs_entry}" ]
                                then
                                        /bin/chown www-data:www-data "${abs_entry}"
                                        /bin/chmod 755 "${abs_entry}"
                                elif [ -f "${abs_entry}" ]
                                then
                                        /bin/chown www-data:www-data "${abs_entry}"
                                        /bin/chmod 644 "${abs_entry}"
                                fi

                                parent_dir="$(/usr/bin/dirname "${abs_entry}")"
                                while [ -n "${parent_dir}" ] && [ "${parent_dir}" != "/" ] && [ "${parent_dir}" != "${target_directory}" ] && [ "${parent_dir}" != "${target_directory}1" ]
                                do
                                        case "${parent_dir}" in
                                                "${target_directory}"/*|"${target_directory}1"/*)
                                                        if [ -d "${parent_dir}" ]
                                                        then
                                                                /bin/chown www-data:www-data "${parent_dir}"
                                                                /bin/chmod 755 "${parent_dir}"
                                                        fi
                                                        ;;
                                                *) break ;;
                                        esac
                                        parent_dir="$(/usr/bin/dirname "${parent_dir}")"
                                done
                        done
                fi
                /bin/rm -f "${local_pkg}"
        done < "${rows_file}"

        /bin/echo "${max_id}" > "${last_id_file}"
fi
/bin/rm -f "${rows_file}"
# STEP 2: Diff local webroot against shadow tree via rsync, upload delta to S3, then INSERT index row into adt_ops
shadow_dir="${target_directory}1"
rsync_excludes="${out_dir}/.excludes.$$"
: > "${rsync_excludes}"
[ -f "${out_dir}/exclusion_list.dat" ] && /bin/cat "${out_dir}/exclusion_list.dat" >> "${rsync_excludes}"

dirs_to_mount="$("${extract_val}" 'DIRECTORIES_TO_MOUNT' 2>/dev/null | /usr/bin/tr ':' ' ' || true)"
for raw_dir in ${dirs_to_mount}
do
        [ -z "${raw_dir}" ] && continue
        rel_m="${raw_dir#${target_directory}/}"
        rel_m="${rel_m#/}"
        rel_m="${rel_m%/}"
        [ -n "${rel_m}" ] && /bin/echo "/${rel_m}/" >> "${rsync_excludes}"
done

if [ ! -d "${shadow_dir}" ]
then
        /bin/mkdir -p "${shadow_dir}"
        /usr/bin/rsync -a --exclude-from="${rsync_excludes}" "${target_directory}/" "${shadow_dir}/"
        /bin/rm -f "${rsync_excludes}"
        exit 0
fi

now_ts="$(/usr/bin/date +%s)"
rnd="$(/usr/bin/shuf -i1000-9999 -n1)"
add_list="${out_dir}/add.${node_id}.${now_ts}.${rnd}.list"
add_tar="${out_dir}/add.${node_id}.${now_ts}.${rnd}.tar.gz"
del_log="${out_dir}/del.${node_id}.${now_ts}.${rnd}.log"
: > "${add_list}"
: > "${del_log}"

#/usr/bin/rsync -ri --checksum --exclude-from="${rsync_excludes}" "${target_directory}/" "${shadow_dir}/" | /usr/bin/awk '/^(>f|>L|cd)/ { $1=""; sub(/^ /, ""); print }' | while IFS= read -r rel_p

/usr/bin/rsync -rti --exclude-from="${rsync_excludes}" "${target_directory}/" "${shadow_dir}/" | /usr/bin/awk '/^(>f|>L|cd)/ { $1=""; sub(/^ /, ""); print }' | while IFS= read -r rel_p
do
        rel_p="${rel_p%/}"
        [ -z "${rel_p}" ] && continue
        src_p="${target_directory}/${rel_p}"
        shd_p="${shadow_dir}/${rel_p}"
        if [ -L "${src_p}" ] || [ -f "${src_p}" ] || [ -d "${src_p}" ]
        then
                /bin/echo "${src_p}" >> "${add_list}"
                /bin/echo "${shd_p}" >> "${add_list}"
        fi
done

/usr/bin/rsync -ri --dry-run --ignore-existing --exclude-from="${rsync_excludes}" "${shadow_dir}/" "${target_directory}/" | /usr/bin/awk '/^(>f|>L|cd)/ { $1=""; sub(/^ /, ""); print }' | while IFS= read -r rel_p
do
        rel_p="${rel_p%/}"
        [ -z "${rel_p}" ] && continue
        src_p="${target_directory}/${rel_p}"
        shd_p="${shadow_dir}/${rel_p}"
        if [ ! -e "${src_p}" ] && [ ! -L "${src_p}" ]
        then
                if [ -d "${shd_p}" ] && [ ! -L "${shd_p}" ]
                then
                        /bin/echo "DIR:${src_p}" >> "${del_log}"
                        /bin/rm -rf "${shd_p}"
                else
                        /bin/echo "${src_p}" >> "${del_log}"
                        /bin/rm -f "${shd_p}"
                fi
        fi
done
/bin/rm -f "${rsync_excludes}"

if [ -s "${del_log}" ]
then
        del_key="filesystem-sync/${bucket_type}/$(/usr/bin/basename "${del_log}")"
        "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${del_log}" "filesystem-sync/${bucket_type}/" "distributed" "no" "${target_directory}"
        run_sql "INSERT INTO adt_ops.adt_filesystem_delta_index (bucket_type, source_node, op_type, s3_key, created_epoch) VALUES ('${bucket_type}', '${node_id}', 'DEL', '${del_key}', ${now_ts});" >/dev/null
fi
/bin/rm -f "${del_log}"

if [ -s "${add_list}" ]
then
        /usr/bin/tar --no-recursion -czf "${add_tar}" -T "${add_list}"
        add_key="filesystem-sync/${bucket_type}/$(/usr/bin/basename "${add_tar}")"
        "${datastore_ops}/PutToDatastore.sh" "${bucket_type}" "${add_tar}" "filesystem-sync/${bucket_type}/" "distributed" "no" "${target_directory}"
        run_sql "INSERT INTO adt_ops.adt_filesystem_delta_index (bucket_type, source_node, op_type, s3_key, created_epoch) VALUES ('${bucket_type}', '${node_id}', 'ADD', '${add_key}', ${now_ts});" >/dev/null
fi
/bin/rm -f "${add_list}" "${add_tar}"

exit 0

