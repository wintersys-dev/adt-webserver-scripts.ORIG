#!/bin/sh
#: Name:        WarnAboutSSLExpiry.sh
#: Purpose:     Validates local SSL certificate expiration within a 7-day (604800s) window and dispatches email alerts on failure.
#: Author:      Peter Winter
#: Date:        30/11/2026
#: Version:     1.0
#:
#: Usage:       WarnAboutSSLExpiry.sh
#:              WarnAboutSSLExpiry.sh [-h|--help]
#:
#: Parameters:
#:   None
#:
#: Environment:
#:   HOME       Resolved automatically from /home/homedir.dat
#:   WEBSITEURL Resolved from environment or via ExtractConfigValue.sh
#:
#: Dependencies:
#:   - /home/homedir.dat
#:   - ${HOME}/utilities/config/ExtractConfigValue.sh
#:   - ${HOME}/services/email/SendEmail.sh
#:   - ${HOME}/ssl/live/${WEBSITE_URL}/fullchain.pem
#:   - External binaries: cat, echo, grep, cut, date, dirname, mkdir, hostname, openssl
#:
#: Exit Codes:
#:   0          SSL certificate is present and valid for more than 7 days
#:   1          Missing /home/homedir.dat, missing dependencies/certificate, or certificate expired/expiring within 7 days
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

# Exit immediately if any command exits with a non-zero status
#set -x
set -e

# Render self-extracting help documentation when -h or --help is supplied
if [ "${1}" = "-h" ] || [ "${1}" = "--help" ]
then
        /usr/bin/grep '^#:' "$0" | /usr/bin/cut -c 4-
        exit 0
fi

# Resolve the server toolkit root directory from /home/homedir.dat
if [ -r /home/homedir.dat ]
then
        HOME="$(/bin/cat /home/homedir.dat)"
else
        /bin/echo "Error: Application root configuration file missing at /home/homedir.dat" >&2
        exit 1
fi

if [ -z "${HOME}" ] || [ ! -d "${HOME}" ]
then
        /bin/echo "Error: Resolved HOME directory '${HOME}' is invalid." >&2
        exit 1
fi

if [ ! -d "${HOME}/runtime/logs/ssl" ]
then
        /bin/mkdir -p "${HOME}/runtime/logs/ssl"
fi

LOG_FILE="${HOME}/runtime/logs/ssl/CheckSSLExpiry.log"

log_error()
{
        error_msg="[$(/bin/date '+%Y-%m-%d %H:%M:%S')] ERROR: ${1}"
        /bin/echo "${error_msg}" >&2

        # Safe append to log file if write access is permitted
        if [ -w "${LOG_FILE}" ] || [ -w "$(/usr/bin/dirname "${LOG_FILE}")" ]
        then
                /bin/echo "${error_msg}" >> "${LOG_FILE}"
        fi
}

# Resolve WEBSITE_URL from environment or toolkit configuration if unset
if [ -z "${WEBSITE_URL}" ]
then
        config_extractor="${HOME}/utilities/config/ExtractConfigValue.sh"
        if [ -f "${config_extractor}" ] && [ -x "${config_extractor}" ]
        then
                WEBSITE_URL="$("${config_extractor}" 'WEBSITEURL')"
        fi
fi

if [ -z "${WEBSITE_URL}" ]
then
        log_error "Unable to resolve WEBSITE_URL from environment or configuration"
        exit 1
fi

# 7 days in seconds (7 * 86400)
EXPIRY_THRESHOLD="604800"
fullchain_file="${HOME}/ssl/live/${WEBSITE_URL}/fullchain.pem"
send_email_script="${HOME}/services/email/SendEmail.sh"
hostname_str="$(/usr/bin/hostname -f 2>/dev/null || /bin/hostname)"

send_alert()
{
        subject="${1}"
        body="${2}"

        if [ -f "${send_email_script}" ] && [ -x "${send_email_script}" ]
        then
                "${send_email_script}" "${subject}" "${body}" "ERROR"
        else
                log_error "Email notification script missing or not executable at ${send_email_script}"
        fi
}

if [ ! -f "${fullchain_file}" ]
then
        msg="SSL certificate file ${fullchain_file} not found on ${hostname_str}"
        log_error "${msg}"
        send_alert "ERROR: SSL Certificate Missing on ${hostname_str}" "ERROR: ${msg}"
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
        msg="SSL certificate (${fullchain_file}) on ${hostname_str} is expired or expires within 7 days (notAfter: ${end_date})"
        log_error "${msg}"
        send_alert "ERROR: SSL Certificate Expiry on ${hostname_str}" "ERROR: ${msg}"
        exit 1
else
        /bin/echo "OK: Existing certificate (${fullchain_file}) is valid for more than 7 days"
        exit 0
fi

