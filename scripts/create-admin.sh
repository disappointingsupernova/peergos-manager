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
#   3. Prompts for the new username only (Peergos generates the password).
#   4. Generates a single-use signup token via 'quota token create', run as PEERGOS_USER.
#   5. Creates the account via the Peergos 'shell useradd' command using a co-process:
#      two named pipes allow line-by-line interaction. The generated password is captured
#      from the shell output and fed back as confirmation without ever touching disk.
#   6. Backs up the peergos-manager config, then adds the new username to
#      -admin-usernames in PEERGOS_ARGS, preserving any existing administrators.
#   7. Restarts the Peergos service and waits for it to come back up.
#   8. Verifies the service is healthy and the -admin-usernames flag is live in the
#      running process.
#   9. Prints the generated password — save it, it cannot be recovered from the server.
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

# Fix log file ownership in PEERGOS_PATH. Peergos initialises its file logger before
# processing -log-to-console, so if any log file is owned by root (from a previous
# invocation as root) every subsequent sudo -u PEERGOS_USER invocation fails.
for logfile in "$PEERGOS_PATH"/peergos.*.log*; do
  [[ -f $logfile ]] || continue
  owner="$(stat -c '%U' "$logfile" 2>/dev/null || true)"
  if [[ $owner != "$PEERGOS_USER" ]]; then
    log "Fixing ownership of $logfile (was $owner)"
    chown "$PEERGOS_USER:$PEERGOS_USER" "$logfile"
  fi
done

# Confirm the commands we need exist in this version's help output.
# Run as PEERGOS_USER with -log-to-console true so Peergos does not try to open
# the log file in PEERGOS_PATH (which may be owned by root from a previous run).
peergos_cmd() {
  sudo -u "$PEERGOS_USER" PEERGOS_PATH="$PEERGOS_PATH" \
    "$JAVA_BIN" -jar "$INSTALL_DIR/Peergos.jar" "$@" 2>&1 || true
}

log "Checking available CLI subcommands..."
toplevel_help="$(peergos_cmd -help 2>&1 || true)"
log "Top-level help output:"
printf '%s\n' "$toplevel_help" | sed 's/^/  /' >&2

# Discover the token generation command by inspecting subcommand help.
# Pass -help AFTER the subcommand name to get help without launching the daemon.
TOKEN_CMD=""
for sub in quota admin; do
  if printf '%s\n' "$toplevel_help" | grep -qw "$sub"; then
    sub_help="$(peergos_cmd "$sub" -help 2>&1 || true)"
    log "'$sub -help' output:"
    printf '%s\n' "$sub_help" | sed 's/^/  /' >&2
    if printf '%s\n' "$sub_help" | grep -qi 'token'; then
      token_sub="$(printf '%s\n' "$sub_help" | grep -i 'token' | awk '{print $1}' | tr -d ':' | head -n1)"
      if [[ -n $token_sub ]]; then
        token_sub_help="$(peergos_cmd "$sub" "$token_sub" -help 2>&1 || true)"
        if printf '%s\n' "$token_sub_help" | grep -qi 'create'; then
          # Extract the create subcommand name, stripping any trailing colon
          create_sub="$(printf '%s\n' "$token_sub_help" | grep -i 'create' | awk '{print $1}' | tr -d ':' | head -n1)"
          TOKEN_CMD="$sub $token_sub $create_sub"
        else
          TOKEN_CMD="$sub $token_sub"
        fi
        log "Token command: $TOKEN_CMD"
        break
      fi
    fi
  fi
done

if [[ -z $TOKEN_CMD ]]; then
  log "Could not identify token generation command from help output."
  log "Inspect the CLI manually:"
  log "  sudo -u $PEERGOS_USER PEERGOS_PATH=$PEERGOS_PATH $JAVA_BIN -jar $INSTALL_DIR/Peergos.jar quota -help"
  log "  sudo -u $PEERGOS_USER PEERGOS_PATH=$PEERGOS_PATH $JAVA_BIN -jar $INSTALL_DIR/Peergos.jar admin -help"
  die "Cannot proceed without knowing the token command. See output above."
fi

# Discover the account creation command and print its help.
SHELL_CMD="shell useradd"
if printf '%s\n' "$toplevel_help" | grep -qw 'shell'; then
  shell_help="$(peergos_cmd shell -help 2>&1 || true)"
  log "'shell -help' output:"
  printf '%s\n' "$shell_help" | sed 's/^/  /' >&2
  useradd_help="$(peergos_cmd shell useradd -help 2>&1 || true)"
  log "'shell useradd -help' output:"
  printf '%s\n' "$useradd_help" | sed 's/^/  /' >&2
else
  log "WARNING: 'shell' not found in top-level help. Will attempt '$SHELL_CMD' anyway."
fi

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
# Run as PEERGOS_USER with -log-to-console true to avoid log file permission issues.
# shellcheck disable=SC2086
token_output="$(sudo -u "$PEERGOS_USER" PEERGOS_PATH="$PEERGOS_PATH" \
  "$JAVA_BIN" -jar "$INSTALL_DIR/Peergos.jar" $TOKEN_CMD 2>&1)" || {
  log "Token command output: $token_output"
  die "Failed to generate a signup token"
}

# The token is a URL fragment or a bare token string depending on version.
# Extract the last non-empty line, which is the token or URL.
token="$(printf '%s\n' "$token_output" | grep -v '^$' | tail -n1)"
[[ -n $token ]] || die "Could not extract token from output. Full output: $token_output"
log "Token generated."

# ------------------------------------------------------------------ create the account

# The Peergos shell useradd prompts in order:
#   1. "Enter Server address" -> server URL
#   2. "Enter username"       -> username
#   3. Prints "Generated password: <words>" (we cannot supply our own)
#   4. "Re-enter password"    -> the generated password fed back
# We use two named pipes to interact with the process line by line,
# capture the generated password, and feed it back as confirmation.

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

in_pipe="$tmpdir/in"
out_file="$tmpdir/out"
mkfifo -m 600 "$in_pipe"

SERVER_URL="http://127.0.0.1:$PEERGOS_HTTP_PORT"
log "Using server: $SERVER_URL"
log "Creating account '$USERNAME' via Peergos shell..."

# Launch the shell, reading from in_pipe, writing stdout+stderr to out_file.
# We open in_pipe for writing first (exec 8>) which would block waiting for a reader,
# so we launch the shell process first with in_pipe as stdin, then open the write end.
# shellcheck disable=SC2086
sudo -u "$PEERGOS_USER" PEERGOS_PATH="$PEERGOS_PATH" \
  "$JAVA_BIN" -jar "$INSTALL_DIR/Peergos.jar" $SHELL_CMD \
  <"$in_pipe" >"$out_file" 2>&1 &
shell_pid=$!

# Now open the write end (the shell is already waiting on the read end)
exec 8>"$in_pipe"

GENERATED_PASSWORD=""

# Poll out_file for new lines, responding to prompts as they appear.
# We stop when the process exits or we have sent all inputs.
for ((attempt=0; attempt<60; attempt++)); do
  sleep 0.5
  # Check if process has exited
  if ! kill -0 "$shell_pid" 2>/dev/null; then break; fi
  content="$(cat "$out_file" 2>/dev/null || true)"
  case "$content" in
    *"Enter Server address"*)
      printf '%s\n' "$SERVER_URL" >&8
      sleep 0.5
      ;;
  esac
  case "$content" in
    *"Enter username"*)
      printf '%s\n' "$USERNAME" >&8
      sleep 0.5
      ;;
  esac
  case "$content" in
    *"Generated password:"*)
      if [[ -z $GENERATED_PASSWORD ]]; then
        line="$(grep 'Generated password:' "$out_file" | head -n1)"
        GENERATED_PASSWORD="${line##*Generated password:}"
        GENERATED_PASSWORD="${GENERATED_PASSWORD## }"
        log "Shell generated a password (will be shown at the end)."
      fi
      ;;
  esac
  case "$content" in
    *"Re-enter password"*|*"Confirm password"*)
      if [[ -n $GENERATED_PASSWORD ]]; then
        printf '%s\n' "$GENERATED_PASSWORD" >&8
        exec 8>&-
        break
      fi
      ;;
  esac
done

exec 8>&- 2>/dev/null || true
wait "$shell_pid" 2>/dev/null || true
shell_output="$(cat "$out_file" 2>/dev/null || true)"

[[ -n $GENERATED_PASSWORD ]] ||
  die "Could not capture the generated password. Shell output:\n$shell_output"

# Confirm success
if ! printf '%s\n' "$shell_output" | grep -qiE 'success|created|registered|welcome|done'; then
  safe_output="$(printf '%s\n' "$shell_output" | grep -viE 'password|token')"
  log "Shell output (sensitive lines hidden):"
  printf '%s\n' "$safe_output" | sed 's/^/  /' >&2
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
  Password:       $GENERATED_PASSWORD
  Administrator:  yes (-admin-usernames $new_admins)
  Service:        $(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)

Save the password somewhere safe — it cannot be recovered from this server.
To verify:
  journalctl -u $SERVICE_NAME | grep -i admin
  sudo $MANAGER_DIR/scripts/status.sh
EOF
