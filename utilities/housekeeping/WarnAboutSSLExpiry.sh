#!/bin/sh
################################################################################
# Script Name : check_ssl_expiry.sh
# System      : Wintersys ADT
# Description : Checks local SSL certificate validity (7-day / 604800s window)
#               and triggers SendEmail.sh with an ERROR status if expiring/expired.
# Author      : Wintersys Admin
# Created     : 2026-11-30
# Usage       : ./check_ssl_expiry.sh [fullchain_file]
################################################################################

set -e

# Resolve the server toolkit root directory from /home/homedir.dat
if [ -r /home/homedir.dat ]
then
        HOME="$(/bin/cat /home/homedir.dat)"
else
        /bin/echo "Application framework configuration file missing at /home/homedir.dat" >&2
        exit 1
fi

if [ -z "${HOME}" ] || [ ! -d "${HOME}" ]
then
        /bin/echo "Error: Resolved HOME directory '${HOME}' is invalid." >&2
        exit 1
fi

# 7 days in seconds (7 * 86400)
EXPIRY_THRESHOLD="604800"
fullchain_file="${HOME}/ssl/live/${WEBSITE_URL}/fullchain.pem"
SEND_EMAIL_SCRIPT="${HOME}/services/email/SendEmail.sh"
HOSTNAME_STR="$(/usr/bin/hostname -f 2>/dev/null || hostname)"

status() {
    printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"
}

if [ ! -f "${fullchain_file}" ]
then
    msg="ERROR: SSL certificate file ${fullchain_file} not found on ${HOSTNAME_STR}"
    status "${msg}"  >&2
    "${SEND_EMAIL_SCRIPT}" "ERROR: SSL Certificate Missing on ${HOSTNAME_STR}" "${msg}"
    exit 1
fi

# openssl x509 -checkend 604800 exits non-zero if certificate expires within 7 days (604800s)
set +e
/usr/bin/openssl x509 -checkend "${EXPIRY_THRESHOLD}" -noout -in "${fullchain_file}" >/dev/null 2>&1
cert_valid="$?"
set -e

if [ "${cert_valid}" -ne 0 ]
then
    end_date="$(/usr/bin/openssl x509 -enddate -noout -in "${fullchain_file}" 2>/dev/null | /usr/bin/cut -d= -f2)"
    msg="ERROR: SSL certificate (${fullchain_file}) on ${HOSTNAME_STR} is expired or expires within 7 days (notAfter: ${end_date})"
    status "${msg}" >&2
    "${SEND_EMAIL_SCRIPT}" "ERROR: SSL Certificate Expiry on ${HOSTNAME_STR}" "${msg}"
    exit 1
else
    /bin/echo "OK: Existing certificate (${fullchain_file}) is valid for more than 7 days"
    exit 0
fi
