#!/usr/bin/env bash
# Shared helpers for peergos-manager. Source this file; do not execute it.

MANAGER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${PEERGOS_MANAGER_CONF:-/etc/peergos-manager/peergos-manager.conf}"

log() { printf '%s [%s] %s\n' "$(date '+%F %T')" "${SCRIPT_NAME:-peergos-manager}" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

require_root() { [[ $EUID -eq 0 ]] || die "This script must be run as root (try: sudo $0)"; }

timestamp() { date +%Y%m%d-%H%M%S; }

# Load the config file and apply defaults for anything not set.
#   load_config --optional   use pure defaults if the file does not exist (install/uninstall)
load_config() {
  if [[ -r $CONFIG_FILE ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
  elif [[ ${1:-} != --optional ]]; then
    die "Config not readable: $CONFIG_FILE (copy config/peergos-manager.conf.example there)"
  fi
  apply_defaults
  validate_config
}

apply_defaults() {
  : "${PEERGOS_USER:=peergos}"
  : "${SERVICE_NAME:=peergos}"
  : "${INSTALL_DIR:=/opt/peergos}"
  : "${MANAGER_DIR:=/opt/peergos-manager}"
  : "${PEERGOS_PATH:=/var/lib/peergos}"
  : "${STATE_DIR:=/var/lib/peergos-manager}"
  : "${GITHUB_REPO:=Peergos/web-ui}"
  : "${GITHUB_TOKEN:=}"
  : "${JAVA_BIN:=java}"
  : "${JAVA_MIN_VERSION:=25}"
  : "${JAVA_OPTS:=}"
  : "${PEERGOS_ARGS:=-log-to-console true}"
  : "${PEERGOS_FIRST_RUN_ARGS:=-generate-token true -quota-upload-limit-seconds 600}"
  : "${KEEP_VERSIONS:=3}"
  : "${HEALTH_WAIT:=60}"
  : "${BACKUP_MAX_MB:=200}"
  : "${PUBLIC_DOMAIN:=}"
  : "${PEERGOS_HTTP_PORT:=8000}"
  : "${PEERGOS_WELLKNOWN_PORT:=8888}"
  : "${TLS_PQ_MODE:=hybrid-only}"
  if [[ -n $PUBLIC_DOMAIN ]]; then
    : "${NGINX_TLS_CERT:=/etc/letsencrypt/live/$PUBLIC_DOMAIN/fullchain.pem}"
    : "${NGINX_TLS_KEY:=/etc/letsencrypt/live/$PUBLIC_DOMAIN/privkey.pem}"
  else
    : "${NGINX_TLS_CERT:=}" "${NGINX_TLS_KEY:=}"
  fi
  : "${CHECK_SCHEDULE:=*-*-* 08:00:00}"
  : "${MAIL_TO:=}"
  # Most SMTP providers reject a From that differs from the login, so prefer SMTP_USER.
  if [[ -z ${MAIL_FROM:-} ]]; then
    if [[ ${SMTP_USER:-} == *@* ]]; then MAIL_FROM=$SMTP_USER
    else MAIL_FROM="peergos-manager@$(hostname -f 2>/dev/null || hostname)"; fi
  fi
  : "${MAIL_METHOD:=auto}"
  : "${SMTP_URL:=}"
  : "${SMTP_USER:=}"
  : "${SMTP_PASSWORD:=}"
  : "${SUBJECT_PREFIX:=[peergos@$(hostname)]}"
}

# Refuse to run with values that could make rm/mv/sed do something destructive.
validate_config() {
  local v p w
  local -a dirs=(INSTALL_DIR MANAGER_DIR PEERGOS_PATH STATE_DIR)
  for v in "${dirs[@]}"; do
    p="${!v}"
    [[ $p =~ ^/[A-Za-z0-9_./+-]+$ && $p != */ && $p != *..* ]] ||
      die "$v must be a plain absolute path (letters, digits, _ . / + -), not '/' and without trailing slash; got '$p'"
  done
  # No directory may sit inside another (prevents one rm/mv from taking out the others).
  for v in "${dirs[@]}"; do
    for w in "${dirs[@]}"; do
      [[ $v == "$w" ]] && continue
      [[ "${!v}/" == "${!w}/"* ]] && die "$v (${!v}) must not be inside $w (${!w})"
    done
  done
  [[ $PEERGOS_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "PEERGOS_USER is not a valid user name: '$PEERGOS_USER'"
  [[ $SERVICE_NAME =~ ^[A-Za-z0-9_.-]+$ ]] || die "SERVICE_NAME is not a valid unit name: '$SERVICE_NAME'"
  [[ $KEEP_VERSIONS =~ ^[0-9]+$ ]] && ((KEEP_VERSIONS >= 2)) || die "KEEP_VERSIONS must be an integer >= 2 (need a rollback target)"
  [[ $HEALTH_WAIT =~ ^[0-9]+$ ]] || die "HEALTH_WAIT must be an integer"
  [[ $BACKUP_MAX_MB =~ ^[0-9]+$ ]] || die "BACKUP_MAX_MB must be an integer"
  [[ $JAVA_MIN_VERSION =~ ^[0-9]+$ ]] || die "JAVA_MIN_VERSION must be an integer"
  [[ $CHECK_SCHEDULE =~ ^[A-Za-z0-9\ :*,/.-]+$ ]] || die "CHECK_SCHEDULE contains unsupported characters"
  [[ $GITHUB_REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPO must look like owner/repo"
  if [[ -n $PUBLIC_DOMAIN ]]; then
    [[ $PUBLIC_DOMAIN =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] ||
      die "PUBLIC_DOMAIN must be a lowercase hostname such as peergos.example.com; got '$PUBLIC_DOMAIN'"
    for v in NGINX_TLS_CERT NGINX_TLS_KEY; do
      [[ ${!v} =~ ^/[A-Za-z0-9_./+-]+$ && ${!v} != *..* ]] || die "$v must be a plain absolute path; got '${!v}'"
    done
  fi
  [[ $TLS_PQ_MODE == hybrid-only || $TLS_PQ_MODE == prefer-hybrid ]] ||
    die "TLS_PQ_MODE must be hybrid-only or prefer-hybrid; got '$TLS_PQ_MODE'"
  for v in PEERGOS_HTTP_PORT PEERGOS_WELLKNOWN_PORT; do
    [[ ${!v} =~ ^[0-9]+$ ]] && ((${!v} >= 1 && ${!v} <= 65535)) || die "$v must be a port number (1-65535)"
  done
}

# set_conf KEY VALUE
# Set one setting in $CONFIG_FILE, replacing any existing assignment or appending a new one.
# Values are single-quoted so they are safe to source. A copy of the old file is kept (once per
# run) under $STATE_DIR/backups/files. Does nothing, and writes nothing, if the value is unchanged.
CONF_BACKUP=""
set_conf() {
  local key=$1 val=$2 sq="'" q tmp line found=0
  [[ $key =~ ^[A-Z][A-Z0-9_]*$ ]] || die "Invalid setting name: $key"
  q="'${val//$sq/$sq\\$sq$sq}'"
  tmp="$(mktemp "$CONFIG_FILE.XXXXXX")"
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == "$key="* ]]; then
      if ((!found)); then printf '%s=%s\n' "$key" "$q"; found=1; fi
    else
      printf '%s\n' "$line"
    fi
  done <"$CONFIG_FILE" >"$tmp"
  if ((!found)); then printf '%s=%s\n' "$key" "$q" >>"$tmp"; fi
  if cmp -s "$tmp" "$CONFIG_FILE"; then rm -f "$tmp"; return 0; fi
  if [[ -z $CONF_BACKUP ]]; then
    install -d -m 700 "$STATE_DIR/backups/files"
    CONF_BACKUP="$STATE_DIR/backups/files/$(basename "$CONFIG_FILE").$(timestamp)"
    cp -a -- "$CONFIG_FILE" "$CONF_BACKUP"
    prune_old "$STATE_DIR/backups/files" "$(basename "$CONFIG_FILE").*" 10
  fi
  chmod --reference="$CONFIG_FILE" "$tmp"
  chown --reference="$CONFIG_FILE" "$tmp"
  mv -f "$tmp" "$CONFIG_FILE"
}

# ---------- reversible file operations ----------

# prune_old <dir> <glob> <keep>   keep the <keep> newest entries matching glob in dir
prune_old() {
  local dir=$1 glob=$2 keep=$3 f
  [[ -d $dir ]] || return 0
  (
    shopt -s nullglob
    cd "$dir" || exit 0
    # shellcheck disable=SC2012,SC2086
    ls -1dt $glob 2>/dev/null | tail -n +$((keep + 1)) | while read -r f; do
      rm -rf -- "${dir:?}/$f"
    done
  )
}

# write_if_changed <src> <dest>
# Installs src at dest only when content differs, keeping a timestamped copy of the old file.
# Returns 0 if dest was changed, 1 if it was already identical (so it is safe to re-run).
write_if_changed() {
  local src=$1 dest=$2
  if [[ -f $dest ]] && cmp -s "$src" "$dest"; then return 1; fi
  if [[ -f $dest ]]; then
    install -d -m 700 "$STATE_DIR/backups/files"
    cp -a -- "$dest" "$STATE_DIR/backups/files/$(basename "$dest").$(timestamp)"
    prune_old "$STATE_DIR/backups/files" "$(basename "$dest").*" 10
  fi
  install -m 644 "$src" "$dest.tmp"
  mv -f "$dest.tmp" "$dest"
}

# ---------- versions ----------

normalize_version() { printf '%s' "${1#v}"; }

# true if $1 is strictly newer than $2
version_gt() {
  [[ $1 != "$2" ]] && [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

installed_version() {
  if [[ -r $INSTALL_DIR/VERSION ]]; then
    tr -d '[:space:]' <"$INSTALL_DIR/VERSION"
  else
    printf 'unknown'
  fi
}

java_major() {
  local raw
  raw="$("$JAVA_BIN" -version 2>&1 | awk -F'"' '/version/ {print $2; exit}')" || true
  raw="${raw%%.*}"
  printf '%s' "${raw%%[!0-9]*}"
}

# ---------- GitHub ----------

github_api() {
  local -a hdr=(-H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -n $GITHUB_TOKEN ]]; then
    hdr+=(-H "Authorization: Bearer $GITHUB_TOKEN")
  fi
  curl -fsSL --max-time 30 --retry 3 "${hdr[@]}" "$1"
}

# release_json [version]  -> JSON for the latest (non-prerelease) or a specific release
release_json() {
  if [[ -z ${1:-} || $1 == latest ]]; then
    github_api "https://api.github.com/repos/$GITHUB_REPO/releases/latest"
  else
    github_api "https://api.github.com/repos/$GITHUB_REPO/releases/tags/v$(normalize_version "$1")"
  fi
}

# ---------- SMTP reachability ----------

# smtp_reachable  -> 0 if a TCP connection to the SMTP host:port succeeds, 1 otherwise.
# Only meaningful when MAIL_METHOD is smtp or auto with SMTP_URL set.
smtp_reachable() {
  [[ -n $SMTP_URL ]] || return 1
  # Strip scheme: smtps://host:port/  or  smtp://host:port
  local hostport; hostport="${SMTP_URL#*://}"; hostport="${hostport%%/*}"
  local host port
  host="${hostport%:*}"
  port="${hostport##*:}"
  [[ $port =~ ^[0-9]+$ ]] || port=25
  # Use bash /dev/tcp for a raw TCP connect — no external tool needed, no nc flag ambiguity
  # (nc -z is BSD netcat only; ncat on Ubuntu does not support it).
  # Wrap in a subshell so the failed open does not kill the caller under set -e.
  ( exec 3>/dev/tcp/"$host"/"$port" ) 2>/dev/null
}

# ---------- email ----------

mail_configured() {
  [[ -n $MAIL_TO && $MAIL_TO != *@example.com* ]] || return 1   # example.com = untouched placeholder
  case "$MAIL_METHOD" in
    smtp) [[ -n $SMTP_URL ]] ;;
    sendmail) command -v sendmail >/dev/null ;;
    auto) [[ -n $SMTP_URL ]] || command -v sendmail >/dev/null ;;
    *) return 1 ;;
  esac
}

# send_mail <subject> <body>
send_mail() {
  local subject="${SUBJECT_PREFIX} ${1//$'\n'/ }" body=$2
  subject="${subject//$'\r'/}"
  mail_configured || { log "Email is not configured (need a real MAIL_TO plus SMTP_URL or a local sendmail). Run configure.sh"; return 1; }

  local method=$MAIL_METHOD
  if [[ $method == auto ]]; then
    if [[ -n $SMTP_URL ]]; then method=smtp; else method=sendmail; fi
  fi

  local message
  message="$(printf 'From: %s\nTo: %s\nSubject: %s\nDate: %s\nMIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' \
    "$MAIL_FROM" "$MAIL_TO" "$subject" "$(date -R)" "$body")"

  case "$method" in
    sendmail)
      command -v sendmail >/dev/null || { log "sendmail not found"; return 1; }
      printf '%s\n' "$message" | sendmail -t -f "$MAIL_FROM"
      ;;
    smtp)
      [[ -n $SMTP_URL ]] || { log "SMTP_URL not set"; return 1; }
      local -a args=(--silent --show-error --ssl-reqd --url "$SMTP_URL" --mail-from "$MAIL_FROM")
      local rcpt
      IFS=',' read -ra rcpts <<<"$MAIL_TO"
      for rcpt in "${rcpts[@]}"; do args+=(--mail-rcpt "${rcpt// /}"); done
      if [[ -n $SMTP_USER ]]; then args+=(--user "$SMTP_USER:$SMTP_PASSWORD"); fi
      printf '%s\n' "$message" | curl "${args[@]}" -T -
      ;;
    *) log "Unknown MAIL_METHOD: $method"; return 1 ;;
  esac
  log "Email sent to $MAIL_TO"
}

# ---------- hooks ----------

# run_hooks <hook-name> [extra-env-var=value ...]
# Runs all executables in /etc/peergos-manager/hooks.d/<hook-name>/ in sorted order.
# Each hook receives the full config as environment and any extra variables passed here.
# A failing hook is logged but never aborts the caller.
# Available hooks: post-install, pre-update, post-update, on-rollback, extra-status-checks, pre-uninstall
run_hooks() {
  local hook=$1; shift
  local hook_dir="/etc/peergos-manager/hooks.d/$hook"
  [[ -d $hook_dir ]] || return 0
  local f
  for f in "$hook_dir"/*; do
    [[ -f $f && -x $f ]] || continue
    log "Running hook: $f"
    if env "$@" \
         PEERGOS_MANAGER_CONF="$CONFIG_FILE" \
         HOOK_NAME="$hook" \
         SERVICE_NAME="$SERVICE_NAME" \
         PEERGOS_PATH="$PEERGOS_PATH" \
         INSTALL_DIR="$INSTALL_DIR" \
         MANAGER_DIR="$MANAGER_DIR" \
         STATE_DIR="$STATE_DIR" \
         PUBLIC_DOMAIN="$PUBLIC_DOMAIN" \
         "$f"; then
      log "Hook $f: ok"
    else
      log "Hook $f: FAILED (exit $?) — continuing"
    fi
  done
}

# ---------- locking ----------

# Only one manager task at a time (update vs. update check).
acquire_lock() {
  mkdir -p "$STATE_DIR"
  exec 9>"$STATE_DIR/lock"
  flock -n 9 || die "Another peergos-manager task is running"
}
