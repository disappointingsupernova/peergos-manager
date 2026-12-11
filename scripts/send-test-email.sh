#!/usr/bin/env bash
# Send a test email using the configured settings.
set -euo pipefail
SCRIPT_NAME=send-test-email
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
load_config
send_mail "Test email" "This is a test from peergos-manager on $(hostname) at $(date -R)."
