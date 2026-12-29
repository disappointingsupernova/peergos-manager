#!/usr/bin/env bash
# Send a test email using the configured SMTP or sendmail settings.
#
# Usage: sudo send-test-email.sh
#
# Sends a single test message to MAIL_TO using whatever method is configured
# (MAIL_METHOD: smtp, sendmail, or auto). Any error from the SMTP server is
# printed. Use this to confirm delivery after running configure.sh.
#
# Configure email settings with: sudo configure.sh
set -euo pipefail
SCRIPT_NAME=send-test-email
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
load_config
[[ ${1:-} == -h || ${1:-} == --help ]] && { sed -n '2,10p' "$0"; exit 0; }
send_mail "Test email" "This is a test from peergos-manager on $(hostname) at $(date -R)."
