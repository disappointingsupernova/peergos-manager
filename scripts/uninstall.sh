#!/usr/bin/env bash
# Remove peergos-manager from this host. The reverse of install.sh.
#
# Usage: sudo uninstall.sh [--dry-run] [--remove-nginx] [--purge-jars] [--purge-config]
#                          [--purge-data] [--remove-user]
#
# Default (no flags): stop and disable the service and timers, remove the systemd unit
# files, and move the installed scripts to STATE_DIR/backups. Everything else is left
# in place so that re-running install.sh brings the server back exactly as it was.
#
# Options:
#   --dry-run       show what would happen without changing anything
#   --remove-nginx  remove the nginx site (backed up first) and reload nginx.
#                   The nginx package and your certificates are left installed.
#   --purge-jars    rename /opt/peergos out of the way
#   --purge-config  rename /etc/peergos-manager out of the way (includes hooks.d)
#   --purge-data    rename /var/lib/peergos out of the way
#   --remove-user   remove the peergos system user (files are never touched)
#
# The --purge-* flags NEVER DELETE. They rename the directory to
# <name>.removed-<timestamp> and print the mv command that reverses it.
# Delete the renamed directories yourself with rm -rf once you are certain.
#
# Packages installed by apt (Java, nginx, etc.) are never removed.
# A data disk stays mounted; run setup-data-disk.sh --detach first if you want it released.
# Runs any scripts in hooks.d/pre-uninstall/ before stopping the service.
# Safe to run repeatedly; steps that are already done are skipped.
set -euo pipefail
SCRIPT_NAME=uninstall
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$SRC/lib/common.sh"
require_root
load_config --optional

DRY=0 JARS=0 CONF=0 DATA=0 USER_RM=0 NGINX_RM=0
while (($#)); do
  case "$1" in
    --dry-run) DRY=1 ;;
    --remove-nginx) NGINX_RM=1 ;;
    --purge-jars) JARS=1 ;;
    --purge-config) CONF=1 ;;
    --purge-data) DATA=1 ;;
    --remove-user) USER_RM=1 ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done

run() { # echo in dry-run mode, otherwise execute
  if ((DRY)); then log "DRY RUN: $*"; else "$@"; fi
}
set_aside() { # <path>  rename to <path>.removed-<ts> (reversible)
  [[ -e $1 ]] || { log "Already gone: $1"; return 0; }
  local to="$1.removed-$(timestamp)"
  run mv "$1" "$to"
  if ((DRY)); then log "Would move $1 -> $to"; else log "Moved $1 -> $to  (undo: mv '$to' '$1')"; fi
}

[[ -d $STATE_DIR ]] && acquire_lock

run_hooks pre-uninstall

units=("$SERVICE_NAME-status-check.timer" "$SERVICE_NAME-status-check.service" "$SERVICE_NAME-update-check.timer" "$SERVICE_NAME-update-check.service" "$SERVICE_NAME.service")

for u in "$SERVICE_NAME-status-check.timer" "$SERVICE_NAME-update-check.timer" "$SERVICE_NAME.service"; do
  if systemctl cat "$u" &>/dev/null; then
    run systemctl disable --now "$u" || log "Could not disable $u (continuing)"
  fi
done

changed=0
for u in "${units[@]}"; do
  if [[ -f /etc/systemd/system/$u ]]; then
    run install -d -m 700 "$STATE_DIR/backups/files" || true
    run cp -a "/etc/systemd/system/$u" "$STATE_DIR/backups/files/$u.$(timestamp)" || true
    run rm -f "/etc/systemd/system/$u"
    log "Removed unit $u (copy in $STATE_DIR/backups/files)"
    changed=1
  fi
done
((changed)) && run systemctl daemon-reload

if ((NGINX_RM)); then
  # Backs the site file up and reloads nginx; the nginx package itself is left installed.
  if ((DRY)); then "$SRC/scripts/setup-nginx.sh" --remove --dry-run || true
  else "$SRC/scripts/setup-nginx.sh" --remove || log "nginx site removal failed (continuing)"; fi
fi

# Also safe when running from the installed copy: the rename keeps the open script valid.
[[ -d $MANAGER_DIR ]] && set_aside "$MANAGER_DIR"

if ((JARS)); then set_aside "$INSTALL_DIR"; fi
if ((CONF)); then set_aside "$(dirname "$CONFIG_FILE")"; fi
if ((DATA)); then set_aside "$PEERGOS_PATH"; fi
if ((USER_RM)) && id "$PEERGOS_USER" &>/dev/null; then
  run userdel "$PEERGOS_USER"   # no -r: files are never removed
  log "Removed user $PEERGOS_USER (files untouched; re-run install.sh to recreate)"
fi

if [[ -r $STATE_DIR/data-disk.state ]]; then
  log "NOTE: the data disk stays mounted at $PEERGOS_PATH (fstab entry and start guard kept, so your data is untouched)."
  log "      To move the data back to the system disk and release the disk first: sudo $SRC/scripts/setup-data-disk.sh --detach"
fi

kept="state ($STATE_DIR)"
((JARS)) || kept+=", jars ($INSTALL_DIR)"
((CONF)) || kept+=", config ($CONFIG_FILE)"
((DATA)) || kept+=", data ($PEERGOS_PATH)"
log "Done. Kept: $kept. Installed packages (Java etc.) are never removed."
if ((DRY)); then log "That was a dry run; nothing was changed."; fi
