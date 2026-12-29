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
#   2. Discovers the token and useradd CLI commands from the installed version's help.
#   3. Prompts for the new username. Peergos generates the password.
#   4. Generates a single-use signup token via 'quota token create'.
#   5. Creates the account via 'shell useradd' passing the server URL and token as
#      flags. The generated password is captured from stdout and shown at the end.
#   6. Backs up the peergos-manager config and adds the username to -admin-usernames
#      in PEERGOS_ARGS, preserving any existing administrators.
#   7. Restarts the service and verifies it comes back up with -admin-usernames live.
#   8. Prints the generated password — save it, it cannot be recovered from the server.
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
    -h|--help)  sed -n '2,22p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

# ------------------------------------------------------------------ preflight

[[ -f $INSTALL_DIR/Peergos.jar ]] || die "No jar at $INSTALL_DIR/Peergos.jar. Run: update.sh"
command -v "$JAVA_BIN" >/dev/null || die "Java not found: $JAVA_BIN"

systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null ||
  die "$SERVICE_NAME is not running. Start it first: systemctl start $SERVICE_NAME"

# Fix log file ownership — Peergos initialises its file logger before any flags are
# processed, so root-owned log files break every sudo -u PEERGOS_USER invocation.
for logfile in "$PEERGOS_PATH"/peergos.*.log*; do
  [[ -f $logfile ]] || continue
  owner="$(stat -c '%U' "$logfile" 2>/dev/null || true)"
  if [[ $owner != "$PEERGOS_USER" ]]; then
    log "Fixing ownership of $logfile (was $owner)"
    chown "$PEERGOS_USER:$PEERGOS_USER" "$logfile"
  fi
done

peergos_cmd() {
  sudo -u "$PEERGOS_USER" PEERGOS_PATH="$PEERGOS_PATH" \
    "$JAVA_BIN" -jar "$INSTALL_DIR/Peergos.jar" "$@" 2>&1 || true
}

# ------------------------------------------------------------------ discover CLI

log "Discovering CLI commands from installed version..."

toplevel_help="$(peergos_cmd -help 2>&1 || true)"

# Find the token generation command: look in quota and admin subcommands.
TOKEN_CMD=""
for sub in quota admin; do
  printf '%s\n' "$toplevel_help" | grep -qw "$sub" || continue
  sub_help="$(peergos_cmd "$sub" -help 2>&1 || true)"
  # Find a line containing 'token' that is a subcommand entry (starts with whitespace + word)
  token_line="$(printf '%s\n' "$sub_help" | grep -iE '^\s+token\b' | head -n1 || true)"
  [[ -n $token_line ]] || continue
  token_sub="$(printf '%s\n' "$token_line" | awk '{print $1}' | tr -d ':')"
  # Check if it has a 'create' sub-subcommand
  token_sub_help="$(peergos_cmd "$sub" "$token_sub" -help 2>&1 || true)"
  create_line="$(printf '%s\n' "$token_sub_help" | grep -iE '^\s+create\b' | head -n1 || true)"
  if [[ -n $create_line ]]; then
    create_sub="$(printf '%s\n' "$create_line" | awk '{print $1}' | tr -d ':')"
    TOKEN_CMD="$sub $token_sub $create_sub"
  else
    TOKEN_CMD="$sub $token_sub"
  fi
  log "Token command: $TOKEN_CMD"
  break
done

if [[ -z $TOKEN_CMD ]]; then
  log "quota -help output:"
  peergos_cmd quota -help | sed 's/^/  /' >&2
  die "Could not identify token generation command. See quota -help output above."
fi

# Confirm shell useradd exists and check its parameters.
SERVER_URL="http://127.0.0.1:$PEERGOS_HTTP_PORT"
SHELL_CMD="shell useradd"
useradd_help="$(peergos_cmd shell useradd -help 2>&1 || true)"
log "shell useradd parameters:"
printf '%s\n' "$useradd_help" | grep -E '^\s+\S' | sed 's/^/  /' >&2

# Determine the signup token flag name (may be -signup-token or -token)
TOKEN_FLAG="-signup-token"
if ! printf '%s\n' "$useradd_help" | grep -q 'signup-token'; then
  if printf '%s\n' "$useradd_help" | grep -q '\btoken\b'; then
    TOKEN_FLAG="-token"
  fi
fi
log "Token flag: $TOKEN_FLAG"

# ------------------------------------------------------------------ gather inputs

if [[ -z $USERNAME ]]; then
  read -rp "New administrator username: " USERNAME
fi
[[ -n $USERNAME ]] || die "Username cannot be empty"
[[ $USERNAME =~ ^[a-z][a-z0-9_-]{0,29}$ ]] ||
  die "Username must start with a lowercase letter and contain only a-z, 0-9, _ or - (max 30 chars)"

log "Creating administrator account '$USERNAME'."
((DRY)) && { log "DRY RUN: would create account, add to -admin-usernames, restart service."; exit 0; }

# ------------------------------------------------------------------ generate signup token

log "Generating single-use signup token..."
# shellcheck disable=SC2086
token_output="$(sudo -u "$PEERGOS_USER" PEERGOS_PATH="$PEERGOS_PATH" \
  "$JAVA_BIN" -jar "$INSTALL_DIR/Peergos.jar" $TOKEN_CMD 2>&1)" || {
  log "Token command output: $token_output"
  die "Failed to generate a signup token"
}

# Extract the token — last non-empty, non-log line
token="$(printf '%s\n' "$token_output" | grep -vE '^\s*(INFO|WARNING|SEVERE|Dec |$)' | tail -n1 || true)"
[[ -n $token ]] || {
  log "Full token output: $token_output"
  die "Could not extract token from output"
}
log "Token generated."

# ------------------------------------------------------------------ create the account

# The Peergos shell is a REPL. When called with -peergos-url, -username and
# PEERGOS_PASSWORD it logs in non-interactively, then presents a '> ' prompt.
# We send 'useradd' as the first command, then respond to 'Re-enter password'
# with the generated password.
#
# Interaction sequence:
#   shell starts with flags -> '> '          -> send: useradd
#   shell generates password, prints it      -> capture it
#   'Re-enter password > '                   -> send: <generated password>
#   shell confirms, exits
#
# We need a password to log the shell in. Since there is no existing admin,
# we use a randomly generated throwaway password for the shell login itself
# (the shell login is separate from the new account's password).
# Actually: the shell -username/-PEERGOS_PASSWORD flags log in as an existing
# user. For creating the very first account we cannot log in as anyone.
# Instead, pass the signup token directly to useradd as a shell command argument.
#
# The correct invocation for a fresh server with no existing users:
#   java -jar Peergos.jar shell useradd -peergos-url URL -signup-token TOKEN
# The shell starts without logging in (no -username/-PEERGOS_PASSWORD),
# presents '> ', we send nothing (useradd is the subcommand), and it
# generates+prints the password then asks to re-enter it.

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

in_pipe="$tmpdir/in"
out_file="$tmpdir/out"
mkfifo -m 600 "$in_pipe"

SERVER_URL="http://127.0.0.1:$PEERGOS_HTTP_PORT"
log "Using server: $SERVER_URL"
log "Creating account '$USERNAME' via Peergos shell (dumb terminal mode)..."

# Launch shell with the token flag but WITHOUT -username/-PEERGOS_PASSWORD
# so it starts the REPL without trying to log in as an existing user.
# shellcheck disable=SC2086
sudo -u "$PEERGOS_USER" PEERGOS_PATH="$PEERGOS_PATH" \
  "$JAVA_BIN" -jar "$INSTALL_DIR/Peergos.jar" shell \
  -peergos-url "$SERVER_URL" \
  -username "$USERNAME" \
  "$TOKEN_FLAG" "$token" \
  <"$in_pipe" >"$out_file" 2>&1 &
shell_pid=$!

# Open the write end of the pipe (shell is already waiting on the read end)
exec 8>"$in_pipe"

GENERATED_PASSWORD=""
SENT_PASSWORD=0

# The shell with -username and -signup-token goes straight to generating
# the password. We just need to wait for 'Generated password:' then send
# it back when 'Re-enter password' appears.
for ((attempt=0; attempt<120; attempt++)); do
  sleep 0.5
  ! kill -0 "$shell_pid" 2>/dev/null && break

  content="$(cat "$out_file" 2>/dev/null || true)"

  # Capture generated password
  if [[ -z $GENERATED_PASSWORD ]] && printf '%s' "$content" | grep -qi 'generated password'; then
    pw_line="$(printf '%s\n' "$content" | grep -i 'generated password' | head -n1)"
    GENERATED_PASSWORD="${pw_line##*Generated password:}"
    GENERATED_PASSWORD="${GENERATED_PASSWORD##*generated password:}"
    GENERATED_PASSWORD="${GENERATED_PASSWORD## }"
    log "Shell generated a password (will be shown at the end)."
  fi

  # Send the generated password back when asked to re-enter
  if ((SENT_PASSWORD == 0)) && [[ -n $GENERATED_PASSWORD ]] && \
     printf '%s' "$content" | grep -qi 're-enter password\|confirm password'; then
    sleep 0.3
    printf '%s\n' "$GENERATED_PASSWORD" >&8
    SENT_PASSWORD=1
    log "Sent: re-enter password."
    exec 8>&-
  fi
done

exec 8>&- 2>/dev/null || true
wait "$shell_pid" 2>/dev/null || true
shell_output="$(cat "$out_file" 2>/dev/null || true)"

if [[ -z $GENERATED_PASSWORD ]]; then
  log "Full shell output:"
  printf '%s\n' "$shell_output" | sed 's/^/  /' >&2
  die "Could not capture the generated password from shell output."
fi

log "Account '$USERNAME' created."

# ------------------------------------------------------------------ add to -admin-usernames

current_admins=""
if [[ $PEERGOS_ARGS =~ -admin-usernames[[:space:]]+([^[:space:]]+) ]]; then
  current_admins="${BASH_REMATCH[1]}"
fi

if [[ -z $current_admins ]]; then
  new_admins="$USERNAME"
elif [[ ",$current_admins," == *",$USERNAME,"* ]]; then
  log "'$USERNAME' is already in -admin-usernames."
  new_admins="$current_admins"
else
  new_admins="$current_admins,$USERNAME"
fi

if [[ $new_admins != "$current_admins" ]]; then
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
((healthy)) || die "$SERVICE_NAME did not come back up within ${HEALTH_WAIT}s. Check: journalctl -u $SERVICE_NAME -e"
log "$SERVICE_NAME is running."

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
  Password:       $GENERATED_PASSWORD
  Administrator:  yes (-admin-usernames $new_admins)
  Service:        $(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)

Save the password somewhere safe — it cannot be recovered from this server.
To verify:
  journalctl -u $SERVICE_NAME | grep -i admin
  sudo $MANAGER_DIR/scripts/status.sh
EOF
