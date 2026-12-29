#!/usr/bin/env bash
# Install or re-install peergos-manager on this host. Safe to re-run at any time.
#
# Usage: sudo ./scripts/install.sh [--no-start] [--no-prompt]
#
# Options:
#   --no-start    do not start the Peergos service after installing (useful for testing)
#   --no-prompt   skip the interactive wizard even on a terminal; stop after creating the
#                 config so you can edit it, then run again
#
# What it does:
#   1. Creates /etc/peergos-manager/peergos-manager.conf from the example (first run only;
#      an existing config is NEVER overwritten). On a terminal, runs the configure.sh wizard.
#   2. Runs check-requirements.sh --install to verify and apt-install prerequisites.
#      Aborts here, before changing anything, if hard requirements cannot be met.
#   3. Creates the peergos system user and data/install/state directories.
#   4. Copies scripts to /opt/peergos-manager (only if changed; old copy backed up).
#   5. Writes systemd units (only if changed; old copy backed up), reloads systemd.
#   6. Downloads and verifies the latest Peergos.jar via update.sh (no-op if current).
#   7. Enables and starts the service and both daily timers (update-check, status-check).
#   8. If PUBLIC_DOMAIN is set: runs setup-nginx.sh, then checks the live Peergos process
#      cmdline and restarts it automatically if -public-domain is missing.
#   9. Runs any scripts in /etc/peergos-manager/hooks.d/post-install/.
#
# Idempotent: every step checks current state first. Re-running after a git pull picks up
# changed scripts and units without touching your config or restarting a healthy service.
# Reverse everything with: sudo scripts/uninstall.sh
set -euo pipefail
SCRIPT_NAME=install
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$SRC/lib/common.sh"
require_root

START=1 PROMPT=1
while (($#)); do
  case "$1" in
    --no-start) START=0 ;;
    --no-prompt) PROMPT=0 ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done

# 1. Config (never overwritten). On a terminal the first run walks you through the settings
#    that matter (email, SMTP server, public domain) and carries straight on with the install.
if [[ ! -e $CONFIG_FILE ]]; then
  install -d -m 755 "$(dirname "$CONFIG_FILE")"
  install -m 640 "$SRC/config/peergos-manager.conf.example" "$CONFIG_FILE"
  log "Created $CONFIG_FILE"
  if ((PROMPT)) && [[ -t 0 ]]; then
    load_config
    "$SRC/scripts/configure.sh"
  else
    log "Not on a terminal (or --no-prompt). Edit the config, or run: sudo $SRC/scripts/configure.sh"
    log "Then run this script again."
    exit 0
  fi
fi
load_config
acquire_lock

# 2. Requirements. Aborts here, before anything is changed, if they cannot be met.
"$SRC/scripts/check-requirements.sh" --install

# 3. User and directories
if ! id "$PEERGOS_USER" &>/dev/null; then
  useradd --system --user-group --home-dir "$PEERGOS_PATH" --no-create-home --shell /usr/sbin/nologin "$PEERGOS_USER"
  log "Created user $PEERGOS_USER"
fi
install -d -m 750 -o "$PEERGOS_USER" -g "$PEERGOS_USER" "$PEERGOS_PATH"
install -d -m 755 "$INSTALL_DIR"
install -d -m 700 "$STATE_DIR" "$STATE_DIR/backups"
chown "root:$PEERGOS_USER" "$CONFIG_FILE"
chmod 640 "$CONFIG_FILE"   # may contain SMTP credentials

# Hooks directory: create subdirs if missing, never remove existing hooks.
for _hook_dir in post-install pre-update post-update on-rollback extra-status-checks pre-uninstall; do
  install -d -m 755 "/etc/peergos-manager/hooks.d/$_hook_dir"
done
unset _hook_dir

# 4. Scripts: stage, compare, swap. The previous copy is kept as a backup.
if [[ $SRC != "$MANAGER_DIR" ]]; then
  stage="$MANAGER_DIR.new"
  rm -rf "${stage:?}"
  install -d -m 755 "$stage"
  cp -a "$SRC/scripts" "$SRC/lib" "$SRC/config" "$SRC/nginx" "$stage/"
  chmod 755 "$stage"/scripts/*.sh
  if [[ -d $MANAGER_DIR ]] && diff -rq "$stage" "$MANAGER_DIR" >/dev/null 2>&1; then
    log "Scripts in $MANAGER_DIR already up to date"
    rm -rf "${stage:?}"
  else
    if [[ -d $MANAGER_DIR ]]; then
      bak="$STATE_DIR/backups/manager-$(timestamp)"
      mv "$MANAGER_DIR" "$bak"
      log "Previous scripts saved to $bak"
      prune_old "$STATE_DIR/backups" 'manager-*' 5
    fi
    mv "$stage" "$MANAGER_DIR"
    log "Installed scripts to $MANAGER_DIR"
  fi
fi

# 5. systemd units (only rewritten if different; old versions are backed up)
render() {
  sed -e "s|@PEERGOS_USER@|$PEERGOS_USER|g" \
      -e "s|@CONFIG_FILE@|$CONFIG_FILE|g" \
      -e "s|@PEERGOS_PATH@|$PEERGOS_PATH|g" \
      -e "s|@MANAGER_DIR@|$MANAGER_DIR|g" \
      -e "s|@CHECK_SCHEDULE@|$CHECK_SCHEDULE|g" \
      "$1"
}
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
units_changed=0 service_unit_changed=0
for pair in "peergos.service:$SERVICE_NAME.service" \
            "peergos-update-check.service:$SERVICE_NAME-update-check.service" \
            "peergos-update-check.timer:$SERVICE_NAME-update-check.timer" \
            "peergos-status-check.service:$SERVICE_NAME-status-check.service" \
            "peergos-status-check.timer:$SERVICE_NAME-status-check.timer"; do
  tmpl="${pair%%:*}" unit="${pair##*:}"
  render "$SRC/systemd/$tmpl" >"$work/$unit"
  if write_if_changed "$work/$unit" "/etc/systemd/system/$unit"; then
    log "Wrote /etc/systemd/system/$unit"
    units_changed=1
    [[ $unit == "$SERVICE_NAME.service" ]] && service_unit_changed=1
  fi
done
((units_changed)) && systemctl daemon-reload

# 6. Peergos jar (no-op if already current; has its own checksum + rollback safety nets)
exec 9>&-   # release our lock so update.sh can take its own
"$MANAGER_DIR/scripts/update.sh"

# 7. Enable. Starting is only done if not already running.
systemctl enable --now "$SERVICE_NAME-update-check.timer"
systemctl enable --now "$SERVICE_NAME-status-check.timer"
systemctl enable "$SERVICE_NAME"
if ((START)); then
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    if ((service_unit_changed)); then
      log "NOTE: the service unit changed but $SERVICE_NAME is running and was left alone. Apply with: systemctl restart $SERVICE_NAME"
    else
      log "$SERVICE_NAME already running; left untouched"
    fi
  else
    systemctl start "$SERVICE_NAME"
    log "Started $SERVICE_NAME"
  fi
fi

# 8. nginx (only when a public domain is configured). A failure here does not undo the install.
if [[ -n $PUBLIC_DOMAIN ]]; then
  "$MANAGER_DIR/scripts/setup-nginx.sh" ||
    log "WARNING: nginx setup did not complete (see above). Peergos itself is installed. Fix it and run: sudo $MANAGER_DIR/scripts/setup-nginx.sh"

  # Peergos must be running with -public-domain to behave correctly behind a TLS proxy.
  # Check the live process args; restart if the flag is missing.
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    peergos_pid="$(systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null || true)"
    if [[ -n $peergos_pid && $peergos_pid != 0 ]] && \
       ! tr '\0' ' ' </proc/"$peergos_pid"/cmdline 2>/dev/null | grep -q -- '-public-domain'; then
      log "Restarting $SERVICE_NAME so it picks up -public-domain $PUBLIC_DOMAIN"
      systemctl restart "$SERVICE_NAME"
      log "Restarted. New signup URL (if first run): journalctl -u $SERVICE_NAME | grep -i token"
    fi
  fi
fi
if ! mail_configured; then
  log "NOTE: email is not configured, so you will not be told about new releases. Run: sudo $MANAGER_DIR/scripts/configure.sh"
fi

run_hooks post-install

cat <<EOF

Done.
  Status:        $MANAGER_DIR/scripts/status.sh
  Logs:          journalctl -u $SERVICE_NAME -f
  Settings:      sudo $MANAGER_DIR/scripts/configure.sh   (email, SMTP, domain; re-runnable)
  nginx / TLS:   sudo $MANAGER_DIR/scripts/setup-nginx.sh (re-run after adding certificates)
  Test email:    $MANAGER_DIR/scripts/send-test-email.sh
  Check updates: $MANAGER_DIR/scripts/check-updates.sh --no-email
  Update:        sudo $MANAGER_DIR/scripts/update.sh      (undo: update.sh --rollback)
  Uninstall:     sudo $MANAGER_DIR/scripts/uninstall.sh   (keeps your data by default)

First run: the PKI sync takes several minutes. The single-use signup URL is in the logs:
  journalctl -u $SERVICE_NAME | grep -i token
Open inbound tcp AND udp 4001 on your firewall/router.
EOF
