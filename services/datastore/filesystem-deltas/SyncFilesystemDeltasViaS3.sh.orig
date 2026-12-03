#!/bin/sh
#: Name:        SyncFilesystemDeltasViaS3.sh
#: Purpose:     Zero-database single-publisher / multi-subscriber filesystem delta synchronizer
#:              over S3 for Build-to-Fleet and Reverse-Proxy-to-Authenticator channels.
#: Topology:    Strict single-publisher (push) and multi-subscriber (pull) ordered via
#:              monotonic S3 manifest sequence files (latest.seq + manifest.<seq>.idx).
#: Author:      Peter Winter
#: Date:        03/12/2026
#: Version:     1.0
#:
#: Usage:       SyncFilesystemDeltasViaS3.sh <push|pull|housekeep|reset> "<target_dir>" <bucket_type> [post_sync_cmd]
#:              SyncFilesystemDeltasViaS3.sh [-h|--help]
#:
#: Parameters:
#:   $1         [Required] Operation mode ("push", "pull", "housekeep", or "reset")
#:   $2         [Required] Local filesystem directory path to synchronize
#:   $3         [Required] Target S3 bucket classification type (e.g., wireguard-auth, fleet-updates)
#:   $4         [Optional] Shell command executed on subscribers after new deltas are applied
#:
#: Environment:
#:   TOOLKIT_ROOT Resolved automatically from /home/homedir.dat (server) or /home/buildhome.dat (build machine)
#:
#: Dependencies:
#:   - /home/homedir.dat or /home/buildhome.dat
#:   - ${TOOLKIT_ROOT}/services/datastore/operations/MountDatastore.sh
#:   - ${TOOLKIT_ROOT}/services/datastore/operations/PutToDatastore.sh
#:   - ${TOOLKIT_ROOT}/services/datastore/operations/GetFromDatastore.sh
#:   - ${TOOLKIT_ROOT}/services/datastore/operations/ListFromDatastore.sh
#:   - ${TOOLKIT_ROOT}/services/datastore/operations/DeleteFromDatastore.sh
#:   - ${TOOLKIT_ROOT}/services/datastore/operations/DatastoreCache.sh
#:   - External binaries: cat, echo, grep, cut, sed, awk, sort, mkdir, rm, kill, rsync, tar
#:
#: Exit Codes:
#:   0          Synchronization, housekeeping, or reset completed cleanly (or no changes pending)
#:   1          Missing toolkit root marker, missing arguments, invalid mode, or S3/archive failure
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


# PUSH MODE (Single designated publisher: e.g., Build Server or Reverse Proxy)
if [ "${operation_mode}" = "push" ]
then
        if [ ! -d "${target_dir}" ]
        then
                /bin/echo "Error: Target directory ${target_dir} does not exist" >&2
                exit 1
        fi

        if [ ! -d "${shadow_dir}" ]
        then
                /bin/mkdir -p "${shadow_dir}"
                /usr/bin/rsync -a "${target_dir}/" "${shadow_dir}/"
                exit 0
        fi

        last_seq="0"
        [ -f "${last_seq_file}" ] && last_seq="$(/bin/cat "${last_seq_file}" 2>/dev/null || /bin/echo "0")"
        case "${last_seq}" in ''|*[!0-9]*) last_seq="0" ;; esac
        next_seq="$(( last_seq + 1 ))"

        add_rel="${outgoing_dir}/add.${next_seq}.rel"
        add_list="${outgoing_dir}/add.${next_seq}.list"
        add_tar="${outgoing_dir}/add.${next_seq}.tar.gz"
        del_rel="${outgoing_dir}/del.${next_seq}.rel"
        del_log="${outgoing_dir}/del.${next_seq}.log"
        manifest_file="${outgoing_dir}/manifest.${next_seq}.idx"
        seq_marker="${outgoing_dir}/latest.seq"
        : > "${add_rel}"; : > "${add_list}"; : > "${del_rel}"; : > "${del_log}"; : > "${manifest_file}"

        /usr/bin/rsync -rli --checksum --dry-run "${target_dir}/" "${shadow_dir}/" | \
                /usr/bin/awk '/^(>f|>L|cL|cd)/ { $1=""; sub(/^ /, ""); print }' | \
                while IFS= read -r rel_path
        do
                rel_path="${rel_path%/}"
                [ -z "${rel_path}" ] && continue
                full_path="${target_dir}/${rel_path}"
                if [ -L "${full_path}" ] || [ -f "${full_path}" ] || [ -d "${full_path}" ]
                then
                        /bin/echo "${rel_path}" >> "${add_rel}"
                        /bin/echo "${full_path}" >> "${add_list}"
                fi
        done

        /usr/bin/rsync -rli --dry-run --delete "${target_dir}/" "${shadow_dir}/" | \
                /usr/bin/awk '/^\*deleting / { sub(/^\*deleting   */, ""); sub(/\/$/, ""); if ($0 != "") print }' | \
                /usr/bin/sort | \
                /usr/bin/awk 'NR == 1 { prev = $0; print; next } index($0, prev "/") != 1 { prev = $0; print }' | \
                while IFS= read -r rel_path
        do
                full_path="${target_dir}/${rel_path}"
                shadow_path="${shadow_dir}/${rel_path}"
                /bin/echo "${rel_path}" >> "${del_rel}"
                if [ -d "${shadow_path}" ] && [ ! -L "${shadow_path}" ]
                then
                        /bin/echo "DIR:${full_path}" >> "${del_log}"
                else
                        /bin/echo "${full_path}" >> "${del_log}"
                fi
        done

        [ ! -s "${del_log}" ] && [ ! -s "${add_list}" ] && { /bin/rm -f "${add_rel}" "${add_list}" "${del_rel}" "${del_log}" "${manifest_file}"; exit 0; }

        if [ -s "${del_log}" ]
        then
                "${datastore_ops_dir}/PutToDatastore.sh" "${bucket_type}" "${del_log}" "${s3_prefix}/" "distributed" "no" "${target_dir}" || exit 1
                /bin/echo "DEL:del.${next_seq}.log" >> "${manifest_file}"
        fi

        if [ -s "${add_list}" ]
        then
                /usr/bin/tar --no-recursion --ignore-failed-read -czf "${add_tar}" -T "${add_list}"
                "${datastore_ops_dir}/PutToDatastore.sh" "${bucket_type}" "${add_tar}" "${s3_prefix}/" "distributed" "no" "${target_dir}" || exit 1
                /bin/echo "ADD:add.${next_seq}.tar.gz" >> "${manifest_file}"
        fi

        "${datastore_ops_dir}/PutToDatastore.sh" "${bucket_type}" "${manifest_file}" "${s3_prefix}/" "distributed" "no" "${target_dir}" || exit 1
        /bin/echo "${next_seq}" > "${seq_marker}"
        "${datastore_ops_dir}/PutToDatastore.sh" "${bucket_type}" "${seq_marker}" "${s3_prefix}/" "distributed" "no" "${target_dir}" || exit 1

        if [ -s "${del_rel}" ]
        then
                while IFS= read -r rel_path
                do
                        [ -z "${rel_path}" ] && continue
                        shadow_path="${shadow_dir}/${rel_path}"
                        if [ -d "${shadow_path}" ] && [ ! -L "${shadow_path}" ]; then /bin/rm -rf "${shadow_path}"; else /bin/rm -f "${shadow_path}"; fi
                done < "${del_rel}"
        fi
        [ -s "${add_rel}" ] && /usr/bin/rsync -a --ignore-missing-args --files-from="${add_rel}" "${target_dir}/" "${shadow_dir}/"

        /bin/echo "${next_seq}" > "${last_seq_file}"
        /bin/rm -f "${add_rel}" "${add_list}" "${add_tar}" "${del_rel}" "${del_log}" "${manifest_file}" "${seq_marker}"
        exit 0
fi

# PULL MODE (Subscribers: e.g., Webservers pulling from Build Server, or Authenticators pulling from Reverse Proxy)
if [ "${operation_mode}" = "pull" ]
then
        /bin/mkdir -p "${target_dir}"
        [ -x "${cache_script}" ] && "${cache_script}" invalidate "${bucket_type}" "${s3_prefix}/latest.seq" "${target_dir}" || true
        /bin/rm -f "${incoming_dir}/latest.seq"

        "${datastore_ops_dir}/GetFromDatastore.sh" "${bucket_type}" "${s3_prefix}/latest.seq" "${incoming_dir}" "${target_dir}" 2>/dev/null || exit 0
        [ ! -f "${incoming_dir}/latest.seq" ] && exit 0

        head_seq="$(/bin/cat "${incoming_dir}/latest.seq" 2>/dev/null || /bin/echo "0")"
        case "${head_seq}" in ''|*[!0-9]*) exit 0 ;; esac

        applied_seq="0"
        [ -f "${last_seq_file}" ] && applied_seq="$(/bin/cat "${last_seq_file}" 2>/dev/null || /bin/echo "0")"
        case "${applied_seq}" in ''|*[!0-9]*) applied_seq="0" ;; esac

        [ "${head_seq}" -le "${applied_seq}" ] && exit 0

        changes_applied="0"
        next_to_apply="$(( applied_seq + 1 ))"
        while [ "${next_to_apply}" -le "${head_seq}" ]
        do
                manifest_name="manifest.${next_to_apply}.idx"
                /bin/rm -f "${incoming_dir}/${manifest_name}"
                "${datastore_ops_dir}/GetFromDatastore.sh" "${bucket_type}" "${s3_prefix}/${manifest_name}" "${incoming_dir}" "${target_dir}"
                [ ! -f "${incoming_dir}/${manifest_name}" ] && exit 1

                while IFS=: read -r op_type pkg_name
                do
                        [ -z "${op_type}" ] || [ -z "${pkg_name}" ] && continue
                        /bin/rm -f "${incoming_dir}/${pkg_name}"
                        "${datastore_ops_dir}/GetFromDatastore.sh" "${bucket_type}" "${s3_prefix}/${pkg_name}" "${incoming_dir}" "${target_dir}"
                        [ ! -f "${incoming_dir}/${pkg_name}" ] && exit 1

                        if [ "${op_type}" = "DEL" ]
                        then
                                while IFS= read -r del_target
                                do
                                        case "${del_target}" in
                                                DIR:"${target_dir}"/*)
                                                        d_path="${del_target#DIR:}"
                                                        [ -d "${d_path}" ] && [ ! -L "${d_path}" ] && /bin/rm -rf "${d_path}"
                                                        ;;
                                                "${target_dir}"/*)
                                                        [ -L "${del_target}" ] || [ -f "${del_target}" ] && /bin/rm -f "${del_target}"
                                                        ;;
                                        esac
                                done < "${incoming_dir}/${pkg_name}"
                        elif [ "${op_type}" = "ADD" ]
                        then
                                /usr/bin/tar -xzf "${incoming_dir}/${pkg_name}" -C / || exit 1
                        fi
                        /bin/rm -f "${incoming_dir}/${pkg_name}"
                done < "${incoming_dir}/${manifest_name}"

                /bin/rm -f "${incoming_dir}/${manifest_name}"
                /bin/echo "${next_to_apply}" > "${last_seq_file}"
                changes_applied="1"
                next_to_apply="$(( next_to_apply + 1 ))"
        done

        if [ "${changes_applied}" = "1" ] && [ -n "${post_sync_cmd}" ]
        then
                /bin/sh -c "${post_sync_cmd}" || true
        fi
        exit 0
fi

/bin/echo "Error: Unknown mode '${operation_mode}'" >&2
exit 1
