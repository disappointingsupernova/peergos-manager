#!/usr/bin/env bash
# Install, update, downgrade or roll back Peergos.jar. Run manually; never run by a timer.
#
# Usage: sudo update.sh [--dry-run] [--version VERSION | --rollback] [--force]
#
# Options:
#   (none)              install the latest release (no-op if already current)
#   --version VERSION   install a specific version, e.g. 1.44.0. Uses the local cache if
#                       the jar is already verified; otherwise downloads and verifies it.
#   --rollback          switch to the newest cached version older than the current one.
#                       No network access needed.
#   --dry-run           show what would happen without changing anything
#   --force             reinstall even if the version already matches
#
# Safety nets:
#   * the jar sha256 must match the digest GitHub publishes; nothing is changed otherwise
#   * releases that publish no digest are refused entirely
#   * every verified jar is cached (up to KEEP_VERSIONS, default 3) so any version can be
#     rolled back to without a network connection
#   * small data files at the top of PEERGOS_PATH are backed up before each version switch
#   * if the service does not stay up for HEALTH_WAIT seconds after starting, the previous
#     jar is restored and the service is restarted on it
#   * if interrupted or killed while the service is stopped, the service is restarted
#     (on the previous jar if the symlink had already been switched)
#   * only one update task runs at a time (flock)
#
# Hooks: pre-update, post-update and on-rollback scripts in
#   /etc/peergos-manager/hooks.d/ are run at the appropriate points.
set -euo pipefail
SCRIPT_NAME=update
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
load_config
require_root

TARGET=latest FORCE=0 ROLLBACK=0 DRY=0
while (($#)); do
  case "$1" in
    --version) TARGET="${2:?--version needs a value}"; shift 2 ;;
    --rollback) ROLLBACK=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

acquire_lock

current="$(installed_version)"
prev_jar="" STOPPED=0 SWITCHED=0 DONE=0 tmp=""

# ---------------------------------------------------------------- helpers

cached_versions() { # ascending
  local f v
  for f in "$INSTALL_DIR"/Peergos-*.jar; do
    [[ -e $f ]] || continue
    v="${f##*/Peergos-}"; printf '%s\n' "${v%.jar}"
  done | sort -V
}

jar_ok() { # <version>  cached jar exists and matches the checksum recorded when it was verified
  local jar="$INSTALL_DIR/Peergos-$1.jar"
  [[ -f $jar && -f $jar.sha256 ]] || return 1
  [[ "$(sha256sum "$jar" | awk '{print $1}')" == "$(tr -d '[:space:]' <"$jar.sha256")" ]]
}

switch_to() { # <jar> <version>   atomic symlink swap
  ln -sfn "$1" "$INSTALL_DIR/Peergos.jar.new"
  mv -T "$INSTALL_DIR/Peergos.jar.new" "$INSTALL_DIR/Peergos.jar"
  printf '%s\n' "$2" >"$INSTALL_DIR/VERSION.new"
  mv -f "$INSTALL_DIR/VERSION.new" "$INSTALL_DIR/VERSION"
}

cleanup() {
  [[ -n $tmp ]] && rm -f "$tmp"
  rm -f "$INSTALL_DIR/Peergos.jar.new" "$INSTALL_DIR/VERSION.new" 2>/dev/null || true
  ((DONE)) && return 0
  if ((SWITCHED)) && [[ -n $prev_jar && -f $prev_jar && $current != unknown ]]; then
    log "Interrupted after switching jars: restoring $current"
    switch_to "$prev_jar" "$current" || true
  fi
  if ((STOPPED)); then
    log "Interrupted while $SERVICE_NAME was stopped: starting it again"
    systemctl start "$SERVICE_NAME" || log "COULD NOT restart $SERVICE_NAME. Run: systemctl start $SERVICE_NAME"
  fi
}
trap cleanup EXIT
trap 'exit 143' TERM HUP   # make sure Ctrl-C / kill still run cleanup (restart the service)
trap 'exit 130' INT

fetch_jar() { # <version> [release-json]   download + verify into the cache (idempotent)
  local ver=$1 json=${2:-} url digest size avail tmpfile
  if jar_ok "$ver"; then log "Using verified cached jar for $ver"; return 0; fi
  [[ -n $json ]] || json="$(release_json "$ver")" || die "Could not fetch release info for $ver from $GITHUB_REPO"
  url="$(jq -r '.assets[] | select(.name=="Peergos.jar") | .browser_download_url' <<<"$json")"
  digest="$(jq -r '.assets[] | select(.name=="Peergos.jar") | .digest // ""' <<<"$json")"
  size="$(jq -r '.assets[] | select(.name=="Peergos.jar") | .size // 0' <<<"$json")"
  [[ -n $url ]] || die "Release $ver has no Peergos.jar asset"
  [[ $digest == sha256:* ]] || die "Release $ver publishes no sha256 digest; refusing to install an unverified jar"

  install -d -m 755 "$INSTALL_DIR"
  avail="$(df -B1 --output=avail "$INSTALL_DIR" | tail -n1 | tr -d ' ')"
  ((avail > size + 200*1024*1024)) || die "Not enough free space in $INSTALL_DIR for a ${size}-byte download"

  tmpfile="$(mktemp "$INSTALL_DIR/.download.XXXXXX")"; tmp=$tmpfile
  log "Downloading $url"
  local -a prog=(-sS); [[ -t 2 ]] && prog=(--progress-bar)
  curl -fL --retry 3 "${prog[@]}" -o "$tmpfile" "$url"
  local actual; actual="$(sha256sum "$tmpfile" | awk '{print $1}')"
  [[ $actual == "${digest#sha256:}" ]] || die "Checksum mismatch (expected ${digest#sha256:}, got $actual). Nothing was changed."
  log "Checksum OK"
  chmod 644 "$tmpfile"
  printf '%s\n' "$actual" >"$INSTALL_DIR/Peergos-$ver.jar.sha256"
  mv -f "$tmpfile" "$INSTALL_DIR/Peergos-$ver.jar"; tmp=""
}

backup_data() { # copy small top-level files (config, sqlite dbs, ...) while the service is stopped
  [[ -d $PEERGOS_PATH ]] || return 0
  local dest files=()
  mapfile -d '' files < <(find "$PEERGOS_PATH" -maxdepth 1 -type f -size -"${BACKUP_MAX_MB}"M -print0)
  ((${#files[@]})) || { log "No small data files to back up"; return 0; }
  dest="$STATE_DIR/backups/data-$(timestamp)-before-$1"
  install -d -m 700 "$dest"
  cp -a -- "${files[@]}" "$dest/"
  prune_old "$STATE_DIR/backups" 'data-*' "$KEEP_VERSIONS"
  log "Backed up ${#files[@]} data file(s) to $dest"
}

apply() { # <version>
  local ver=$1 jar="$INSTALL_DIR/Peergos-$1.jar" was_active=0 healthy=1 i
  systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && was_active=1
  [[ -L $INSTALL_DIR/Peergos.jar ]] && prev_jar="$(readlink -f "$INSTALL_DIR/Peergos.jar")"

  if ((was_active)); then log "Stopping $SERVICE_NAME"; systemctl stop "$SERVICE_NAME"; STOPPED=1; fi
  run_hooks pre-update FROM_VERSION="$current" TO_VERSION="$ver"
  backup_data "$current"
  switch_to "$jar" "$ver"; SWITCHED=1

  if ((was_active)); then
    log "Starting $SERVICE_NAME and waiting ${HEALTH_WAIT}s to confirm it stays up"
    systemctl start "$SERVICE_NAME"; STOPPED=0
    for ((i = 0; i < HEALTH_WAIT; i += 2)); do
      sleep 2
      systemctl is-active --quiet "$SERVICE_NAME" || { healthy=0; break; }
    done
    if ((!healthy)); then
      local msg="Change from $current to $ver FAILED the health check."
      if [[ -n $prev_jar && -f $prev_jar && $current != unknown ]]; then
        log "$msg Restoring $current"
        systemctl stop "$SERVICE_NAME" || true
        switch_to "$prev_jar" "$current"
        systemctl start "$SERVICE_NAME" || true
        msg+=" Rolled back to $current."
      else
        msg+=" No previous version to roll back to."
      fi
      DONE=1
      msg+=" Logs: journalctl -u $SERVICE_NAME -e"
      run_hooks on-rollback FROM_VERSION="$ver" ROLLED_BACK_TO="$current"
      mail_configured && send_mail "Change to $ver FAILED" "$msg" || true
      die "$msg"
    fi
  fi
  DONE=1
}

# ---------------------------------------------------------------- decide

json=""
if ((ROLLBACK)); then
  [[ $current != unknown ]] || die "Cannot roll back: current version is unknown"
  new_version=""
  while read -r v; do
    if version_gt "$current" "$v" && jar_ok "$v"; then new_version=$v; fi
  done < <(cached_versions)
  [[ -n $new_version ]] || die "No verified cached version older than $current in $INSTALL_DIR (have: $(cached_versions | paste -sd' ' -))"
elif [[ $TARGET == latest ]]; then
  json="$(release_json latest)" || die "Could not fetch latest release from $GITHUB_REPO"
  new_version="$(normalize_version "$(jq -r '.tag_name' <<<"$json")")"
else
  new_version="$(normalize_version "$TARGET")"
fi
[[ $new_version =~ ^[0-9][A-Za-z0-9._-]*$ ]] || die "Refusing odd version string: '$new_version'"

log "Installed: $current  Target: $new_version"
if [[ $current == "$new_version" && -e $INSTALL_DIR/Peergos.jar && $FORCE -eq 0 ]]; then
  log "Already at $new_version. Nothing to do."
  exit 0
fi

if ((DRY)); then
  if jar_ok "$new_version"; then src="cached jar"; else src="download from $GITHUB_REPO + sha256 verify"; fi
  log "DRY RUN: would switch $current -> $new_version ($src), back up data, restart $SERVICE_NAME if running."
  log "Undo afterwards with: $MANAGER_DIR/scripts/update.sh --version $current"
  exit 0
fi

# ---------------------------------------------------------------- act

fetch_jar "$new_version" "$json"
apply "$new_version"
log "Peergos is now at $new_version (undo: $MANAGER_DIR/scripts/update.sh --rollback)"

# Keep the newest KEEP_VERSIONS jars (plus their checksums), never the active one.
active="$(readlink -f "$INSTALL_DIR/Peergos.jar")"
mapfile -t all < <(cached_versions | sort -rV)
for v in "${all[@]:KEEP_VERSIONS}"; do
  [[ "$INSTALL_DIR/Peergos-$v.jar" == "$active" ]] && continue
  log "Pruning cached $v"
  rm -f "$INSTALL_DIR/Peergos-$v.jar" "$INSTALL_DIR/Peergos-$v.jar.sha256"
done

if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && mail_configured; then
  send_mail "Now running $new_version" "Peergos on $(hostname) changed from $current to $new_version and is running." || true
fi

run_hooks post-update FROM_VERSION="$current" TO_VERSION="$new_version"
