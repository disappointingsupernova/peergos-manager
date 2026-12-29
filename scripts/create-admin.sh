#!/usr/bin/env bash
# Create a new Peergos administrator account on a running peergos-manager installation.
#
# Usage: sudo create-admin.sh [--username NAME] [--dry-run]
#
# Options:
#   --username NAME   Peergos username for the new account (prompted if not given)
#   --dry-run         show what would happen without changing anything
#
# What it does:
#   1. Verifies the Peergos service is running and the JAR is present.
#   2. Checks the installed version's CLI help to confirm command availability.
#   3. Prompts for the new username and password (password never written anywhere).
#   4. Generates a single-use signup token via 'quota token create', run as PEERGOS_USER.
#   5. Creates the account via the Peergos 'shell' command, feeding credentials via stdin
#      through a named pipe so they never appear in process arguments or the journal.
#   6. Backs up the peergos-manager config, then adds the new username to
#      -admin-usernames in PEERGOS_ARGS, preserving any existing administrators.
#   7. Restarts the Peergos service and waits for it to come back up.
#   8. Verifies the service is healthy and the -admin-usernames flag is live in the
#      running process.
#
# Nothing is changed if any step fails before the config is written.
# Existing users, storage quotas, encryption keys and stored data are never touched.
set -euo pipefail
SCRIPT_NAME=create-admin
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
require_root
load_config

USERNAME="" DRY=0
while (($#)); do
  case "$1" in
    --username) USERNAME="${2:?--username needs a value}"; shift 2 ;;
    --dry-run)  DRY=1; shift ;;
    -h|--help)  sed -n '2,30p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

run() { if ((DRY)); then log "DRY RUN: $*"; else "$@"; fi; }

# ------------------------------------------------------------------ preflight

[[ -f $INSTALL_DIR/Peergos.jar ]] || die "No jar at $INSTALL_DIR/Peergos.jar. Run: update.sh"
command -v "$JAVA_BIN" >/dev/null || die "Java not found: $JAVA_BIN"

systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null ||
  die "$SERVICE_NAME is not running. Start it first: systemctl start $SERVICE_NAME"

# Confirm the commands we need exist in this version's help output.
# Run as PEERGOS_USER so the help invocation uses the same environment as the daemon.
peergos_help() {
  sudo -u "$PEERGOS_USER" PEERGOS_PATH="$PEERGOS_PATH" \
    "$JAVA_BIN" -jar "$INSTALL_DIR/Peergos.jar" "$@" 2>&1 || true
}

log "Checking CLI help for 'quota token create'..."
if ! peergos_help quota | grep -q 'token'; then
  die "'quota token' does not appear in this version's help. Check: java -jar Peergos.jar quota"
fi

log "Checking CLI help for 'shell'..."
if ! peergos_help help 2>&1 | grep -qiE 'shell|useradd'; then
  # Older versions may use a different subcommand name; warn but continue.
  log "WARNING: 'shell' not found in help output. Will attempt anyway."
fi

# ------------------------------------------------------------------ gather inputs

if [[ -z $USERNAME ]]; then
  read -rp "New administrator username: " USERNAME
fi
[[ -n $USERNAME ]] || die "Username cannot be empty"
[[ $USERNAME =~ ^[a-z][a-z0-9_-]{0,29}$ ]] ||
  die "Username must start with a lowercase letter and contain only a-z, 0-9, _ or - (max 30 chars)"

# Read the password twice without echoing. Never stored, never passed as an argument.
PASSWORD="" PASSWORD2=""
while true; do
  read -rsp "Password for $USERNAME: " PASSWORD; echo
  [[ ${#PASSWORD} -ge 8 ]] || { echo "  Password must be at least 8 characters."; continue; }
  read -rsp "Repeat password: " PASSWORD2; echo
  [[ $PASSWORD == "$PASSWORD2" ]] && break
  echo "  Passwords did not match. Try again."
done
PASSWORD2=""  # clear immediately

log "Creating administrator account '$USERNAME'."
((DRY)) && { log "DRY RUN: would create account, add to -admin-usernames, restart service."; exit 0; }

# ------------------------------------------------------------------ generate signup token

log "Generating single-use signup token..."
# Run as PEERGOS_USER. Capture only the token line; nothing else is kept.
token_output="$(sudo -u "$PEERGOS_USER" PEERGOS_PATH="$PEERGOS_PATH" \
  "$JAVA_BIN" -jar "$INSTALL_DIR/Peergos.jar" quota token create 2>&1)" || {
  log "quota token create output: $token_output"
  die "Failed to generate a signup token"
}

# The token is a URL fragment or a bare token string depending on version.
# Extract the last non-empty line, which is the token or URL.
token="$(printf '%s\n' "$token_output" | grep -v '^$' | tail -n1)"
[[ -n $token ]] || die "Could not extract token from output. Full output: $token_output"
log "Token generated."

# ------------------------------------------------------------------ create the account

# Feed credentials via a named pipe so they never appear in /proc/<pid>/cmdline,
# the journal, or any shell history. The pipe is in a tmpdir that is cleaned up on exit.
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"; PASSWORD=""' EXIT
pipe="$tmpdir/peergos-input"
mkfifo -m 600 "$pipe"

# The Peergos shell 'useradd' command reads: username, password, password-confirm, token.
# Write them to the pipe in a background subshell so the main shell can launch Peergos.
{
  printf '%s\n' "$USERNAME"
  printf '%s\n' "$PASSWORD"
  printf '%s\n' "$PASSWORD"
  printf '%s\n' "$token"
} >"$pipe" &
pipe_pid=$!

log "Creating account '$USERNAME' via Peergos shell..."
shell_output="$(sudo -u "$PEERGOS_USER" PEERGOS_PATH="$PEERGOS_PATH" \
  "$JAVA_BIN" -jar "$INSTALL_DIR/Peergos.jar" shell useradd <"$pipe" 2>&1)" || {
  wait "$pipe_pid" 2>/dev/null || true
  # Scrub any accidental password echo from the output before logging.
  safe_output="$(printf '%s\n' "$shell_output" | sed "s/${PASSWORD}/[REDACTED]/g")"
  log "shell useradd output: $safe_output"
  die "Account creation failed"
}
wait "$pipe_pid" 2>/dev/null || true
PASSWORD=""  # clear as soon as we no longer need it

# Confirm the account appears in the output.
if ! printf '%s\n' "$shell_output" | grep -qi "success\|created\|$USERNAME"; then
  safe_output="$(printf '%s\n' "$shell_output" | sed "s/${PASSWORD}/[REDACTED]/g" 2>/dev/null || printf '%s\n' "$shell_output")"
  log "Unexpected shell output: $safe_output"
  die "Account creation may have failed — check the output above"
fi
log "Account '$USERNAME' created."

# ------------------------------------------------------------------ add to -admin-usernames

# Extract the current -admin-usernames value from PEERGOS_ARGS (may be absent).
current_admins=""
if [[ $PEERGOS_ARGS =~ -admin-usernames[[:space:]]+([^[:space:]]+) ]]; then
  current_admins="${BASH_REMATCH[1]}"
fi

# Build the new comma-separated admin list, avoiding duplicates.
if [[ -z $current_admins ]]; then
  new_admins="$USERNAME"
elif [[ ",$current_admins," == *",$USERNAME,"* ]]; then
  log "'$USERNAME' is already in -admin-usernames. Skipping config change."
  new_admins="$current_admins"
else
  new_admins="$current_admins,$USERNAME"
fi

if [[ $new_admins != "$current_admins" ]]; then
  # Build the new PEERGOS_ARGS: remove any existing -admin-usernames flag, then append.
  new_args="$(printf '%s' "$PEERGOS_ARGS" |
    sed -E 's/-admin-usernames[[:space:]]+[^[:space:]]+[[:space:]]?//' |
    sed 's/[[:space:]]*$//')"
  new_args="$new_args -admin-usernames $new_admins"

  log "Backing up config and updating PEERGOS_ARGS..."
  set_conf PEERGOS_ARGS "$new_args"
  log "PEERGOS_ARGS updated: $new_args"
else
  log "Config unchanged (username already present)."
fi

# ------------------------------------------------------------------ restart and verify

log "Restarting $SERVICE_NAME to apply -admin-usernames..."
systemctl restart "$SERVICE_NAME"

log "Waiting up to ${HEALTH_WAIT}s for $SERVICE_NAME to come back up..."
healthy=0
for ((i = 0; i < HEALTH_WAIT; i += 2)); do
  sleep 2
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    healthy=1; break
  fi
done

if ((!healthy)); then
  die "$SERVICE_NAME did not come back up within ${HEALTH_WAIT}s. Check: journalctl -u $SERVICE_NAME -e"
fi
log "$SERVICE_NAME is running."

# Confirm -admin-usernames is live in the running process cmdline.
peergos_pid="$(systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null || true)"
if [[ -n $peergos_pid && $peergos_pid != 0 ]]; then
  live_args="$(tr '\0' ' ' </proc/"$peergos_pid"/cmdline 2>/dev/null || true)"
  if printf '%s' "$live_args" | grep -q -- "-admin-usernames"; then
    log "Verified: -admin-usernames is present in the running process."
  else
    log "WARNING: -admin-usernames not found in the running process cmdline."
    log "         Check: journalctl -u $SERVICE_NAME -e"
  fi
fi

# ------------------------------------------------------------------ done

cat >&2 <<EOF

Done.
  Account:        $USERNAME
  Administrator:  yes (-admin-usernames $new_admins)
  Service:        $(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)

To verify:
  journalctl -u $SERVICE_NAME | grep -i admin
  sudo $MANAGER_DIR/scripts/status.sh
EOF
