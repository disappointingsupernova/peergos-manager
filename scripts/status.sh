#!/usr/bin/env bash
# One-screen report: service state, versions, Java, data size, timer.
set -uo pipefail
SCRIPT_NAME=status
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
load_config

current="$(installed_version)"
latest="$(normalize_version "$(release_json latest 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null)")"

echo "Service:    $SERVICE_NAME ($(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true), $(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || true))"
echo "Installed:  $current"
if [[ -z $latest ]]; then
  echo "Latest:     (could not reach GitHub)"
elif [[ $current != unknown ]] && ! version_gt "$latest" "$current"; then
  echo "Latest:     $latest (up to date)"
else
  echo "Latest:     $latest  <-- update available: sudo $MANAGER_DIR/scripts/update.sh"
fi
if command -v "$JAVA_BIN" >/dev/null; then
  echo "Java:       $(java_major) (need >= $JAVA_MIN_VERSION)"
else
  echo "Java:       not found"
fi
echo "Data:       $PEERGOS_PATH ($(du -sh "$PEERGOS_PATH" 2>/dev/null | cut -f1))"
echo "Cached:     $(for f in "$INSTALL_DIR"/Peergos-*.jar; do [[ -e $f ]] && { v="${f##*/Peergos-}"; printf '%s ' "${v%.jar}"; }; done) (undo a change: update.sh --rollback)"
echo "Update chk: $(systemctl is-active "$SERVICE_NAME-update-check.timer" 2>/dev/null || true); next: $(systemctl list-timers "$SERVICE_NAME-update-check.timer" --no-legend 2>/dev/null | awk '{print $1, $2}')"
echo "Last note:  $(cat "$STATE_DIR/last_notified_version" 2>/dev/null || echo none)"
echo
systemctl --no-pager -n 10 status "$SERVICE_NAME" 2>/dev/null | tail -n 12 || true
