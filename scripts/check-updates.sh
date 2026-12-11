#!/usr/bin/env bash
# Check for a newer Peergos release and email a notice. Never installs anything.
#   check-updates.sh                 notify once per new version
#   check-updates.sh --no-email      just print the result
#   check-updates.sh --force-notify  email even if this version was already announced
# Exit codes: 0 up to date or notified, 10 update available (with --no-email), 1 error.
set -euo pipefail
SCRIPT_NAME=check-updates
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
load_config

SEND=1 FORCE=0
while (($#)); do
  case "$1" in
    --no-email) SEND=0 ;;
    --force-notify) FORCE=1 ;;
    --quiet) ;; # accepted for the systemd unit; output already goes to the journal
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done

acquire_lock

# A check that silently stops working defeats the point, so after 3 consecutive failures
# (e.g. GitHub unreachable, repo renamed, rate limited) send one email about the checker itself.
fail_file="$STATE_DIR/consecutive_failures"
if ! json="$(release_json latest)"; then
  n=$(( $(cat "$fail_file" 2>/dev/null || echo 0) + 1 ))
  printf '%s\n' "$n" >"$fail_file"
  if ((n == 3)) && ((SEND)) && mail_configured; then
    send_mail "Update check is failing" "The Peergos release check on $(hostname) has failed $n times in a row while fetching releases from $GITHUB_REPO. You will not be told about new versions until it is fixed. Try: $MANAGER_DIR/scripts/check-updates.sh --no-email" || true
  fi
  die "Could not fetch latest release from $GITHUB_REPO (consecutive failures: $n)"
fi
rm -f "$fail_file"
latest="$(normalize_version "$(jq -r '.tag_name' <<<"$json")")"
current="$(installed_version)"
log "Installed: $current  Latest: $latest"

if [[ $current != unknown ]] && ! version_gt "$latest" "$current"; then
  log "Up to date."
  exit 0
fi

state_file="$STATE_DIR/last_notified_version"
if ((SEND)) && ((!FORCE)) && [[ -r $state_file && $(<"$state_file") == "$latest" ]]; then
  log "Already notified about $latest."
  exit 0
fi

release_url="$(jq -r '.html_url' <<<"$json")"
published="$(jq -r '.published_at' <<<"$json")"
notes="$(jq -r '.body // ""' <<<"$json" | tr -d '\r' | head -c 3000)"

body="$(cat <<EOF
A new Peergos release is available on $(hostname).

  Installed: $current
  Latest:    $latest (published $published)
  Release:   $release_url

To update (nothing has been changed automatically):

  sudo $MANAGER_DIR/scripts/update.sh

Release notes:
------------------------------------------------------------
$notes
------------------------------------------------------------
EOF
)"

if ((!SEND)); then
  printf '%s\n' "$body"
  exit 10
fi

send_mail "Update available: $latest (installed: $current)" "$body" || die "Failed to send email"
mkdir -p "$STATE_DIR"
printf '%s\n' "$latest" >"$state_file"
