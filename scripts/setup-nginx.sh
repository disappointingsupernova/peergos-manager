#!/usr/bin/env bash
# Create or refresh the nginx reverse-proxy site for Peergos (Ubuntu/Debian layout).
#
# Usage: sudo setup-nginx.sh [--dry-run] [--remove] [--force]
#
# Options:
#   (none)      apply: install nginx if missing, render the site config, test with
#               'nginx -t', and reload nginx. Safe to re-run at any time, in particular
#               after adding or renewing TLS certificates.
#   --dry-run   print the rendered config without writing or reloading anything
#   --remove    remove the site and reload nginx. The nginx package and certificates
#               are left in place. Backed up before removal.
#   --force     overwrite a site file even if it was not created by this script
#
# Requires PUBLIC_DOMAIN to be set in the config:
#   sudo configure.sh --set PUBLIC_DOMAIN=peergos.example.org
#
# Certificate behaviour:
#   no certificate at NGINX_TLS_CERT   -> HTTP-only placeholder (serves /.well-known
#                                         for ACME challenges; everything else gets a
#                                         'certificate not installed yet' page)
#   certificate present                -> full HTTPS site with HTTP->HTTPS redirect,
#                                         post-quantum TLS (see TLS_PQ_MODE), HSTS,
#                                         and proxy to Peergos on PEERGOS_HTTP_PORT
#   nothing changed since last run     -> 'Site already up to date. Nothing to do.'
#
# TLS modes (set TLS_PQ_MODE in the config or via configure.sh):
#   hybrid-only    TLS 1.3 only, hybrid ML-KEM key exchange (X25519MLKEM768 etc.).
#                  No classical fallback. Needs nginx with OpenSSL 3.5+.
#   prefer-hybrid  Hybrid first, classical fallback for older clients.
#
# Safety nets:
#   * new config tested with 'nginx -t' before nginx is reloaded; previous site
#     restored if the test fails
#   * only a site file carrying this script's marker is ever overwritten or removed
#     (unless --force)
#   * every replaced file is backed up to STATE_DIR/backups/files/
set -euo pipefail
SCRIPT_NAME=setup-nginx
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
load_config
require_root

DRY=0 REMOVE=0 FORCE=0
while (($#)); do
  case "$1" in
    --dry-run) DRY=1 ;;
    --remove) REMOVE=1 ;;
    --force) FORCE=1 ;;
    -h|--help) sed -n '2,38p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done

acquire_lock
TEMPLATES="$MANAGER_ROOT/nginx"
NGINX_CONF_DIR="${NGINX_CONF_DIR:-/etc/nginx}"   # overridable for testing
SITE="$SERVICE_NAME.conf"
AVAIL="$NGINX_CONF_DIR/sites-available/$SITE"
ENABLED="$NGINX_CONF_DIR/sites-enabled/$SITE"
MARKER="# Managed by peergos-manager"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

run() { if ((DRY)); then log "DRY RUN: $*"; else "$@"; fi; }

owned_by_us() { [[ ! -e $1 ]] || grep -qF "$MARKER" "$1" || ((FORCE)); }

reload_nginx() {
  if systemctl is-active --quiet nginx; then run systemctl reload nginx
  else run systemctl enable --now nginx; fi
}

backup_file() { # <file>
  [[ -f $1 ]] || return 0
  run install -d -m 700 "$STATE_DIR/backups/files"
  run cp -a -- "$1" "$STATE_DIR/backups/files/$(basename "$1").$(timestamp)"
}

# ------------------------------------------------------------------ remove
if ((REMOVE)); then
  command -v nginx >/dev/null || { log "nginx is not installed; nothing to remove"; exit 0; }
  owned_by_us "$AVAIL" || die "$AVAIL was not created by peergos-manager; use --force to remove it anyway"
  if [[ ! -e $AVAIL && ! -L $ENABLED ]]; then log "Site already removed."; exit 0; fi
  backup_file "$AVAIL"
  run rm -f "$ENABLED" "$AVAIL"
  if ((!DRY)); then
    nginx -t || die "nginx config test failed after removal; check /etc/nginx manually"
    reload_nginx
  fi
  log "Removed the nginx site. Undo: sudo $0   (a copy of the old file is in $STATE_DIR/backups/files)"
  exit 0
fi

# ------------------------------------------------------------------ apply
[[ -n $PUBLIC_DOMAIN ]] || die "PUBLIC_DOMAIN is not set. Run: sudo configure.sh   (or configure.sh --set PUBLIC_DOMAIN=peergos.example.org)"
owned_by_us "$AVAIL" || die "$AVAIL exists but was not created by peergos-manager. Move it aside or use --force."

if ! command -v nginx >/dev/null; then
  log "nginx is not installed"
  command -v apt-get >/dev/null || die "Install nginx with your package manager, then re-run"
  run env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y nginx
  ((DRY)) && log "DRY RUN: would continue once nginx is installed"
fi
[[ -d $NGINX_CONF_DIR/sites-available || $DRY -eq 1 ]] || die "Expected the Debian/Ubuntu nginx layout ($NGINX_CONF_DIR/sites-available)"

# Decide mode from what is on disk right now.
mode=http
if [[ -r $NGINX_TLS_CERT && -r $NGINX_TLS_KEY ]]; then mode=https; fi
log "Domain: $PUBLIC_DOMAIN   mode: $mode"
if [[ $mode == https ]]; then
  log "Certificate: $NGINX_TLS_CERT"
  if command -v openssl >/dev/null; then
    openssl x509 -in "$NGINX_TLS_CERT" -noout -checkend 0 >/dev/null || log "WARNING: the certificate has EXPIRED"
    openssl x509 -in "$NGINX_TLS_CERT" -noout -checkend 1209600 >/dev/null || log "WARNING: the certificate expires within 14 days"
    for h in "$PUBLIC_DOMAIN" "app.$PUBLIC_DOMAIN"; do
      [[ "$(openssl x509 -in "$NGINX_TLS_CERT" -noout -checkhost "$h" 2>&1)" == *"does match"* ]] ||
        log "WARNING: the certificate does not cover $h. Peergos apps need $PUBLIC_DOMAIN and *.$PUBLIC_DOMAIN"
    done
  fi
else
  log "No readable certificate at $NGINX_TLS_CERT (key: $NGINX_TLS_KEY), so installing the HTTP-only placeholder."
  log "Obtain a certificate covering $PUBLIC_DOMAIN and *.$PUBLIC_DOMAIN (wildcards need a DNS-01 challenge),"
  log "set NGINX_TLS_CERT / NGINX_TLS_KEY if it lives elsewhere, then re-run this script."
fi

# nginx >= 1.25.1 wants "http2 on;" and warns about the old listen parameter.
http2_listen=" http2" http2_directive="# http2 enabled via the listen parameter"
if command -v nginx >/dev/null; then
  nv="$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9.]*\).*|\1|p')"
  if [[ -n $nv ]] && { [[ $nv == 1.25.1 ]] || version_gt "$nv" 1.25.1; }; then
    http2_listen="" http2_directive="http2 on;"
  fi
fi

# Post-quantum key exchange. Hybrid ML-KEM groups need OpenSSL 3.5 or later at run time.
HYBRID_GROUPS="X25519MLKEM768:SecP256r1MLKEM768:SecP384r1MLKEM1024"
CLASSIC_GROUPS="X25519:secp256r1:secp384r1"
tls_protocols="TLSv1.3" tls_groups=$HYBRID_GROUPS
if [[ $mode == https ]]; then
  ossl=""
  if command -v nginx >/dev/null; then
    ossl="$(nginx -V 2>&1 | sed -n 's/.*running with OpenSSL \([0-9][0-9.]*\).*/\1/p' | head -n1)"
    [[ -n $ossl ]] || ossl="$(nginx -V 2>&1 | sed -n 's/.*built with OpenSSL \([0-9][0-9.]*\).*/\1/p' | head -n1)"
  fi
  has_mlkem=0
  if [[ -n $ossl ]] && { [[ $ossl == 3.5.0 ]] || version_gt "$ossl" 3.5.0; }; then has_mlkem=1; fi
  if ((DRY)) && [[ -z $ossl ]]; then has_mlkem=1; fi   # nginx not installed yet: assume Ubuntu 26.04's

  case "$TLS_PQ_MODE" in
    hybrid-only)
      ((has_mlkem)) || die "TLS_PQ_MODE=hybrid-only needs nginx running with OpenSSL 3.5 or later (found: ${ossl:-unknown}). Ubuntu 26.04 has it. Otherwise set TLS_PQ_MODE=prefer-hybrid. Nothing was changed."
      log "TLS: hybrid post-quantum only (TLS 1.3, $HYBRID_GROUPS). No classical fallback; clients without hybrid support cannot connect. OpenSSL $ossl."
      ;;
    prefer-hybrid)
      tls_protocols="TLSv1.2 TLSv1.3"
      if ((has_mlkem)); then
        tls_groups="$HYBRID_GROUPS/$CLASSIC_GROUPS"
        log "TLS: hybrid post-quantum preferred, classical fallback for older clients. OpenSSL $ossl."
      else
        tls_groups=$CLASSIC_GROUPS
        log "WARNING: nginx runs with OpenSSL ${ossl:-unknown}, which has no ML-KEM. TLS will be classical only, with no post-quantum protection."
      fi
      ;;
  esac
fi

sed -e "s|@DOMAIN@|$PUBLIC_DOMAIN|g" \
    -e "s|@TLS_PQ_MODE@|$TLS_PQ_MODE|g" \
    -e "s|@TLS_PROTOCOLS@|$tls_protocols|g" \
    -e "s|@TLS_GROUPS@|$tls_groups|g" \
    -e "s|@TLS_CERT@|$NGINX_TLS_CERT|g" \
    -e "s|@TLS_KEY@|$NGINX_TLS_KEY|g" \
    -e "s|@HTTP_PORT@|$PEERGOS_HTTP_PORT|g" \
    -e "s|@WELLKNOWN_PORT@|$PEERGOS_WELLKNOWN_PORT|g" \
    -e "s|@HTTP2_LISTEN@|$http2_listen|g" \
    -e "s|@HTTP2_DIRECTIVE@|$http2_directive|g" \
    "$TEMPLATES/peergos-$mode.conf.template" >"$work/site.conf"

if [[ -f $AVAIL && -L $ENABLED ]] && cmp -s "$work/site.conf" "$AVAIL"; then
  log "Site already up to date. Nothing to do."
else
  if ((DRY)); then
    log "DRY RUN: would write $AVAIL, link it into sites-enabled, run nginx -t and reload. Rendered config:"
    sed 's/^/    | /' "$work/site.conf" >&2
    exit 0
  fi

  # Remember the current state so a failed test can put everything back.
  had_site=0 had_link=0
  [[ -f $AVAIL ]] && { had_site=1; cp -a "$AVAIL" "$work/previous.conf"; }
  [[ -L $ENABLED ]] && had_link=1

  write_if_changed "$work/site.conf" "$AVAIL" || true
  ln -sfn "$AVAIL" "$ENABLED"

  if ! nginx -t 2>"$work/test.log"; then
    sed 's/^/  nginx: /' "$work/test.log" >&2
    if ((had_site)); then cp -a "$work/previous.conf" "$AVAIL"; else rm -f "$AVAIL"; fi
    if ((!had_link)); then rm -f "$ENABLED"; fi
    die "nginx rejected the new config. The previous state has been restored; nothing was reloaded."
  fi
  reload_nginx
  log "nginx site $SITE is active ($mode)."
fi

# ------------------------------------------------------------------ advice
if [[ -z "$(ss -H -ltn "sport = :$PEERGOS_HTTP_PORT" 2>/dev/null || true)" ]]; then
  log "NOTE: nothing is listening on 127.0.0.1:$PEERGOS_HTTP_PORT yet. Is Peergos running? (systemctl status $SERVICE_NAME)"
  log "      If Peergos uses another port, set PEERGOS_HTTP_PORT / PEERGOS_WELLKNOWN_PORT and re-run."
fi
for h in "$PUBLIC_DOMAIN" "check.$PUBLIC_DOMAIN"; do
  getent hosts "$h" >/dev/null || log "NOTE: DNS for $h does not resolve. Add A records for $PUBLIC_DOMAIN and *.$PUBLIC_DOMAIN."
done
if command -v ufw >/dev/null && [[ "$(ufw status 2>/dev/null || true)" == "Status: active"* ]]; then
  log "NOTE: ufw is active. If not already done: sudo ufw allow 80,443/tcp && sudo ufw allow 4001"
fi
log "If PUBLIC_DOMAIN was only just set, restart Peergos so it gets -public-domain: sudo systemctl restart $SERVICE_NAME"
