#!/usr/bin/env bash
# Comprehensive health report for a running Peergos server.
#
# Usage: sudo status.sh [--email]
#
# Options:
#   (none)   print the full report to stdout
#   --email  also send the warnings list by email if any warnings are found.
#            Only sends if SMTP is reachable first — a network outage does not cause
#            a silent failure. Does nothing if email is not configured.
#
# Sections:
#   Service          peergos.service active and enabled
#   Versions         installed vs latest on GitHub; warns if an update is available
#   Data             disk usage; data disk mounted (if a dedicated disk is attached)
#   TLS / nginx      certificate expiry (warns at 14 days), wildcard coverage,
#                    nginx proxying to a live Peergos port (when PUBLIC_DOMAIN is set)
#   Firewall         iptables/ip6tables catch-all ACCEPT rule detection
#   Email            SMTP configured; TCP connect to the SMTP server
#   Custom checks    any executable scripts in hooks.d/extra-status-checks/
#                    (output lines starting with '[warn] ' become warnings)
#   Timers           update-check and status-check timer state and next run time
#
# A peergos-status-check.timer runs 'status.sh --email' daily at CHECK_SCHEDULE.
# It is enabled automatically by install.sh.
set -uo pipefail
SCRIPT_NAME=status
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
load_config

DO_EMAIL=0
if [[ ${1:-} == --email ]]; then DO_EMAIL=1
elif [[ ${1:-} == -h || ${1:-} == --help ]]; then sed -n '2,25p' "$0"; exit 0
elif [[ -n ${1:-} ]]; then echo "Unknown argument: $1" >&2; exit 1
fi

# Warnings are collected here; non-empty at the end triggers the email.
warnings=()
warn_collect() { warnings+=("$*"); printf '  [warn] %s\n' "$*"; }
ok()           { printf '  [ ok ] %s\n' "$*"; }

# ---------- service ----------
echo "Service"
svc_state="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
svc_enabled="$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || true)"
if [[ $svc_state == active ]]; then
  ok "$SERVICE_NAME is $svc_state ($svc_enabled)"
else
  warn_collect "$SERVICE_NAME is $svc_state ($svc_enabled)"
fi

# ---------- versions ----------
echo "Versions"
current="$(installed_version)"
latest="$(normalize_version "$(release_json latest 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null)")"
ok "installed: $current"
if [[ -z $latest ]]; then
  warn_collect "could not reach GitHub to check for updates"
elif [[ $current != unknown ]] && version_gt "$latest" "$current"; then
  warn_collect "update available: $latest (run: sudo $MANAGER_DIR/scripts/update.sh)"
else
  ok "latest: $latest (up to date)"
fi
ok "cached: $(for f in "$INSTALL_DIR"/Peergos-*.jar; do [[ -e $f ]] && { v="${f##*/Peergos-}"; printf '%s ' "${v%.jar}"; }; done)"

# ---------- data ----------
echo "Data"
ok "$PEERGOS_PATH ($(du -sh "$PEERGOS_PATH" 2>/dev/null | cut -f1))"
if [[ -r $STATE_DIR/data-disk.state ]]; then
  disk_uuid="$(source "$STATE_DIR/data-disk.state"; printf '%s' "${UUID:-}")"
  disk_src="$(findmnt -n -o SOURCE --mountpoint "$PEERGOS_PATH" 2>/dev/null || true)"
  if [[ -n $disk_src && "$(blkid -s UUID -o value "$disk_src" 2>/dev/null || true)" == "$disk_uuid" ]]; then
    disk_enc="$(source "$STATE_DIR/data-disk.state"; [[ ${ENCRYPTED:-0} == 1 ]] && echo ', LUKS-encrypted' || true)"
    ok "data disk: $disk_src mounted$disk_enc, $(df -h --output=avail "$PEERGOS_PATH" | tail -n1 | tr -d ' ') free"
  else
    warn_collect "data disk NOT MOUNTED (UUID $disk_uuid) — Peergos will refuse to start. See: setup-data-disk.sh --status"
  fi
fi

# ---------- TLS / nginx ----------
if [[ -n $PUBLIC_DOMAIN ]]; then
  echo "TLS / nginx"
  if [[ -r $NGINX_TLS_CERT && -r $NGINX_TLS_KEY ]]; then
    if command -v openssl >/dev/null; then
      if ! openssl x509 -in "$NGINX_TLS_CERT" -noout -checkend 0 2>/dev/null; then
        warn_collect "TLS certificate has EXPIRED ($NGINX_TLS_CERT)"
      elif ! openssl x509 -in "$NGINX_TLS_CERT" -noout -checkend 1209600 2>/dev/null; then
        days=$(( $(openssl x509 -in "$NGINX_TLS_CERT" -noout -enddate 2>/dev/null \
                   | sed 's/notAfter=//' | xargs -I{} date -d '{}' +%s) - $(date +%s) ))
        days=$(( days / 86400 ))
        warn_collect "TLS certificate expires in ${days} days ($NGINX_TLS_CERT)"
      else
        expiry="$(openssl x509 -in "$NGINX_TLS_CERT" -noout -enddate 2>/dev/null | sed 's/notAfter=//')"
        ok "certificate valid, expires $expiry"
      fi
      for h in "$PUBLIC_DOMAIN" "app.$PUBLIC_DOMAIN"; do
        if [[ "$(openssl x509 -in "$NGINX_TLS_CERT" -noout -checkhost "$h" 2>&1)" != *"does match"* ]]; then
          warn_collect "certificate does not cover $h (need $PUBLIC_DOMAIN and *.$PUBLIC_DOMAIN)"
        fi
      done
    fi
    # Check nginx is actually proxying to a live Peergos port
    if systemctl is-active --quiet nginx 2>/dev/null; then
      if curl -fsSL --max-time 5 "http://127.0.0.1:$PEERGOS_HTTP_PORT" >/dev/null 2>&1; then
        ok "nginx -> Peergos on port $PEERGOS_HTTP_PORT: reachable"
      else
        warn_collect "nginx is running but Peergos is not responding on 127.0.0.1:$PEERGOS_HTTP_PORT"
      fi
    else
      warn_collect "nginx is not running (PUBLIC_DOMAIN=$PUBLIC_DOMAIN is set)"
    fi
  else
    warn_collect "no TLS certificate at $NGINX_TLS_CERT — nginx is serving HTTP only. Run: sudo setup-nginx.sh after obtaining a certificate."
  fi
fi

# ---------- firewall ----------
echo "Firewall"
ipt_ok=1
for _ipt in iptables ip6tables; do
  command -v "$_ipt" >/dev/null || continue
  _rules="$($_ipt -S INPUT 2>/dev/null)" || continue
  if grep -qE '^-A INPUT -j ACCEPT$' <<<"$_rules"; then
    warn_collect "$_ipt: unconditional ACCEPT rule — DROP policy is bypassed, all ports open. Run: check-requirements.sh"
    ipt_ok=0
  fi
done
((ipt_ok)) && ok "no catch-all ACCEPT rules detected"
unset _ipt _rules ipt_ok

# ---------- email / SMTP ----------
echo "Email"
if mail_configured; then
  ok "configured: method=$MAIL_METHOD to=$MAIL_TO"
  if [[ $MAIL_METHOD == smtp || ( $MAIL_METHOD == auto && -n $SMTP_URL ) ]]; then
    if smtp_reachable; then ok "SMTP server reachable ($SMTP_URL)"
    else warn_collect "cannot reach SMTP server at $SMTP_URL (TCP connect failed)"
    fi
  fi
else
  warn_collect "email not configured — you will not receive update or health notices. Run: sudo configure.sh"
fi

# ---------- custom checks (hooks) ----------
hook_dir="/etc/peergos-manager/hooks.d/extra-status-checks"
if [[ -d $hook_dir ]]; then
  echo "Custom checks"
  for _hook in "$hook_dir"/*; do
    [[ -f $_hook && -x $_hook ]] || continue
    # Capture output; lines starting with '[warn]' are added to the warnings array.
    while IFS= read -r _line; do
      printf '  %s\n' "$_line"
      [[ $_line == '[warn]'* ]] && warnings+=("${_line#'[warn] '}")
    done < <(PEERGOS_MANAGER_CONF="$CONFIG_FILE" HOOK_NAME=extra-status-checks \
               SERVICE_NAME="$SERVICE_NAME" PEERGOS_PATH="$PEERGOS_PATH" \
               INSTALL_DIR="$INSTALL_DIR" MANAGER_DIR="$MANAGER_DIR" \
               STATE_DIR="$STATE_DIR" PUBLIC_DOMAIN="$PUBLIC_DOMAIN" \
               "$_hook" 2>&1 || true)
  done
  unset _hook _line
fi

# ---------- timers ----------
echo "Timers"
ok "update-check: $(systemctl is-active "$SERVICE_NAME-update-check.timer" 2>/dev/null || true); next: $(systemctl list-timers "$SERVICE_NAME-update-check.timer" --no-legend 2>/dev/null | awk '{print $1, $2}')"
ok "status-check: $(systemctl is-active "$SERVICE_NAME-status-check.timer" 2>/dev/null || true); next: $(systemctl list-timers "$SERVICE_NAME-status-check.timer" --no-legend 2>/dev/null | awk '{print $1, $2}')"
ok "last notified version: $(cat "$STATE_DIR/last_notified_version" 2>/dev/null || echo none)"

# ---------- recent logs ----------
echo
systemctl --no-pager -n 5 status "$SERVICE_NAME" 2>/dev/null | tail -n 7 || true

# ---------- email if warnings ----------
if ((DO_EMAIL)); then
  if ((${#warnings[@]} == 0)); then
    log "No warnings found; no email sent."
  elif ! mail_configured; then
    log "Warnings found but email is not configured."
  elif ! smtp_reachable; then
    log "Warnings found but SMTP server is unreachable; skipping email."
  else
    body="$(printf 'Health check warnings on %s:\n\n' "$(hostname)")"
    for w in "${warnings[@]}"; do body+="  - $w"$'\n'; done
    body+=$'\nRun status.sh on the host for the full report.'
    send_mail "Health warnings ($(hostname))" "$body"
  fi
fi
