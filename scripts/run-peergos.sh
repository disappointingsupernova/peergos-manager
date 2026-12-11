#!/usr/bin/env bash
# Service entrypoint (called by systemd). Builds the command line from the config.
set -euo pipefail
SCRIPT_NAME=run-peergos
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
load_config

[[ -f $INSTALL_DIR/Peergos.jar ]] || die "No jar at $INSTALL_DIR/Peergos.jar (run scripts/update.sh)"
command -v "$JAVA_BIN" >/dev/null || die "Java not found: $JAVA_BIN"
(( $(java_major || echo 0) >= JAVA_MIN_VERSION )) || die "Java >= $JAVA_MIN_VERSION required"

export PEERGOS_PATH

args=(daemon)
if [[ ! -f $PEERGOS_PATH/config ]]; then
  log "First run: no $PEERGOS_PATH/config yet, adding first-run args. The initial PKI sync can take several minutes."
  read -ra first <<<"$PEERGOS_FIRST_RUN_ARGS"
  args+=("${first[@]}")
fi
read -ra extra <<<"$PEERGOS_ARGS"
args+=("${extra[@]}")

# PUBLIC_DOMAIN is a shortcut for the two flags the Peergos docs require behind a TLS proxy.
# Anything already given explicitly in PEERGOS_ARGS wins.
if [[ -n $PUBLIC_DOMAIN ]]; then
  [[ " $PEERGOS_ARGS " == *" -public-server "* ]] || args+=(-public-server true)
  [[ " $PEERGOS_ARGS " == *" -public-domain "* ]] || args+=(-public-domain "$PUBLIC_DOMAIN")
fi

read -ra jopts <<<"$JAVA_OPTS"
log "Starting Peergos $(installed_version) with args: ${args[*]}"
exec "$JAVA_BIN" "${jopts[@]}" -jar "$INSTALL_DIR/Peergos.jar" "${args[@]}"
