#!/usr/bin/env bash
# Find spare disks and dedicate one to the Peergos data directory (PEERGOS_PATH). Reversible.
#
# Usage: sudo setup-data-disk.sh [MODE] [OPTIONS]
#
# Modes:
#   (none)       choose a spare disk interactively and attach it (ERASES the disk)
#   --list       list every disk and explain why each is or is not spare (read-only)
#   --status     show whether a data disk is attached, its encryption state, and free space
#   --detach     copy the data back to the system disk and release the disk
#   --grow       expand the partition, LUKS container (if encrypted), and ext4 filesystem
#                to fill the underlying block device after you have enlarged it in your
#                hypervisor or storage system. Peergos keeps running throughout.
#   --dry-run    show what the current mode would do without changing anything
#
# Attach options:
#   --device PATH      use this disk instead of the interactive picker
#                      (use a stable /dev/disk/by-id/... path for scripts)
#   --confirm NAME     confirm the disk name non-interactively (must match, e.g. sdb)
#   --encrypt          LUKS2-encrypt the disk; key file stored on the OS disk
#   --no-encrypt       plain ext4, skip the encryption question
#   --allow-unencrypted-keystore
#                      accept storing the LUKS key on an OS disk that is not encrypted
#   --recovery-passphrase-file FILE
#                      read the LUKS recovery passphrase from FILE (for unattended runs)
#   --checksum         verify the data copy by file checksum rather than size+mtime (slower)
#   --allow-removable  also offer removable disks (USB sticks, card readers)
#
# Detach options:
#   --yes              skip the confirmation prompt
#
# A disk is only offered for attach when it is completely unused:
#   no partitions, no partition table, no filesystem/RAID/LVM signature, not mounted,
#   not swap, not held by another device, not read-only, at least 1 GiB.
# Attaching ERASES the disk. Confirmation requires typing the disk name (e.g. sdb).
#
# Attach sequence (with Peergos stopped):
#   GPT + partition -> [LUKS2 + key + crypttab] -> ext4 -> copy data -> verify ->
#   keep old dir as PEERGOS_PATH.pre-disk-TIMESTAMP -> immutable mount point ->
#   fstab entry (UUID, nofail) -> mount -> systemd RequiresMountsFor= drop-in -> start
# Any failure before completion undoes every step. --detach is the way back.
set -euo pipefail
SCRIPT_NAME=setup-data-disk
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
require_root
load_config

# Overridable so the script can be tested without touching the real system files.
FSTAB="${FSTAB_FILE:-/etc/fstab}"
CRYPTTAB="${CRYPTTAB_FILE:-/etc/crypttab}"
KEYS_DIR="${KEYS_DIR:-/etc/cryptsetup-keys.d}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
DROPIN="$SYSTEMD_DIR/$SERVICE_NAME.service.d/data-disk.conf"
STATE="$STATE_DIR/data-disk.state"
LABEL="peergos-data"
MAPPER="$SERVICE_NAME-data"
KEYFILE="$KEYS_DIR/$MAPPER.key"
MARKER="# peergos-manager data disk for $PEERGOS_PATH (managed by setup-data-disk.sh)"
MOUNT_OPTS="defaults,noatime,nofail,x-systemd.device-timeout=30s"
CRYPT_OPTS="luks,nofail"
MIN_BYTES=$((1024 ** 3))
MARGIN=$((1024 ** 3))
MIN_PASSPHRASE=12
DISK_TYPES=" disk "
[[ ${PGM_ALLOW_LOOP:-} == 1 ]] && DISK_TYPES=" disk loop "   # test hook: loop devices as disks

MODE=attach DRY=0 DEVICE="" CONFIRM="" CHECKSUM=0 ALLOW_RM=0 YES=0
ENCRYPT="" ALLOW_PLAIN_KEYSTORE=0 RECOVERY_FILE="" RECOVERY=""
while (($#)); do
  case "$1" in
    --list) MODE=list ;;
    --status) MODE=status ;;
    --detach) MODE=detach ;;
    --grow) MODE=grow ;;
    --dry-run) DRY=1 ;;
    --device) DEVICE="${2:?--device needs a path}"; shift ;;
    --confirm) CONFIRM="${2:?--confirm needs the disk name}"; shift ;;
    --encrypt) ENCRYPT=1 ;;
    --no-encrypt) ENCRYPT=0 ;;
    --allow-unencrypted-keystore) ALLOW_PLAIN_KEYSTORE=1 ;;
    --recovery-passphrase-file) RECOVERY_FILE="${2:?--recovery-passphrase-file needs a path}"; shift ;;
    --checksum) CHECKSUM=1 ;;
    --allow-removable) ALLOW_RM=1 ;;
    --yes) YES=1 ;;
    -h|--help) sed -n '2,42p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done

# Test hook: make the script fail at a named step to exercise the rollback paths.
fail_point() { if [[ ${PGM_TEST_FAIL_AT:-} == "$1" ]]; then die "test failure injected at $1"; fi; }

human() { numfmt --to=iec --suffix=B "$1"; }
yesno() { local a; read -rp "$1 [$( [[ $2 == Y ]] && echo Y/n || echo y/N )]: " a; a=${a:-$2}; [[ $a =~ ^[Yy] ]]; }

apt_get_install() { # waits for unattended-upgrades instead of failing on the dpkg lock
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y "$@" >/dev/null
}

need_tools() {
  local t missing=() pkgs=()
  for t in "$@"; do command -v "$t" >/dev/null || missing+=("$t"); done
  ((${#missing[@]} == 0)) && return 0
  for t in "${missing[@]}"; do
    case "$t" in rsync) pkgs+=(rsync) ;; cryptsetup) pkgs+=(cryptsetup-bin) ;; esac
  done
  if ((${#pkgs[@]} == ${#missing[@]})) && ((DRY)); then
    log "Would install ${pkgs[*]}"; return 0
  fi
  if ((${#pkgs[@]} == ${#missing[@]})) && command -v apt-get >/dev/null && [[ $MODE != list ]]; then
    log "Installing ${pkgs[*]}"
    apt_get_install "${pkgs[@]}"
    need_tools "$@"; return
  fi
  die "Missing tools: ${missing[*]}"
}

# /etc/crypttab is processed at boot by systemd-cryptsetup-generator, which Ubuntu ships in
# its own package.
need_crypttab_support() {
  local g
  for g in /usr/lib/systemd/system-generators/systemd-cryptsetup-generator /lib/systemd/system-generators/systemd-cryptsetup-generator; do
    [[ -x $g ]] && return 0
  done
  ((DRY)) && { log "Would install systemd-cryptsetup (needed to unlock the disk at boot)"; return 0; }
  log "Installing systemd-cryptsetup (unlocks the disk at boot from /etc/crypttab)"
  apt_get_install systemd-cryptsetup || die "Could not install systemd-cryptsetup; the disk could not be unlocked at boot"
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# ------------------------------------------------------------------ disk discovery

declare -a D_PATH=() D_KNAME=() D_SIZE=() D_DESC=() D_WHY=()

scan_disks() {
  local path kname type size model serial tran ro rm fstype pttype mnt nchild sig holders why
  D_PATH=() D_KNAME=() D_SIZE=() D_DESC=() D_WHY=()
  # "-" stands in for empty fields: read collapses consecutive tabs, which would shift columns.
  while IFS=$'\t' read -r path kname type size model serial tran ro rm fstype pttype mnt nchild; do
    [[ $DISK_TYPES == *" $type "* ]] || continue
    why=()
    [[ $ro == true || $ro == 1 ]] && why+=("read-only")
    [[ ($rm == true || $rm == 1) && $ALLOW_RM -eq 0 ]] && why+=("removable (see --allow-removable)")
    ((size >= MIN_BYTES)) || why+=("smaller than 1 GiB")
    ((nchild == 0)) || why+=("has $nchild partition(s)")
    [[ $pttype == - ]] || why+=("has a $pttype partition table")
    [[ $fstype == - ]] || why+=("contains $fstype")
    [[ $mnt == - ]] || why+=("mounted at $mnt")
    if [[ $fstype == - && $pttype == - ]]; then
      sig="$(wipefs --no-act --noheadings --output TYPE "$path" 2>/dev/null | sort -u | paste -sd, - || true)"
      [[ -z $sig ]] || why+=("signature: $sig")
    fi
    holders="$(ls -A "/sys/class/block/$kname/holders" 2>/dev/null | paste -sd, - || true)"
    [[ -z $holders ]] || why+=("in use by $holders")
    if awk -v p="$path" 'NR > 1 && $1 == p { found = 1 } END { exit !found }' /proc/swaps; then why+=("used as swap"); fi

    D_PATH+=("$path") D_KNAME+=("$kname") D_SIZE+=("$size")
    D_DESC+=("$(printf '%s %s %s' "$model" "$serial" "$tran" | sed 's/\(^\| \)-\( \|$\)/ /g; s/  */ /g; s/^ //; s/ $//')")
    D_WHY+=("$(IFS=';'; printf '%s' "${why[*]:-}" | sed 's/;/; /g')")
  done < <(lsblk -J -b -o PATH,KNAME,TYPE,SIZE,MODEL,SERIAL,TRAN,RO,RM,FSTYPE,PTTYPE,MOUNTPOINT |
    jq -r 'def f: if . == null or . == "" then "-" else (tostring | gsub("[\t\n]"; " ") | sub(" +$"; "")) end;
           .blockdevices[] | [ (.path|f), (.kname|f), (.type|f), (.size|f), (.model|f), (.serial|f),
             (.tran|f), (.ro|f), (.rm|f), (.fstype|f), (.pttype|f), (.mountpoint|f),
             ((.children // []) | length | tostring) ] | @tsv')
}

by_id() { # stable /dev/disk/by-id name for a whole disk, falling back to the kernel path
  local l
  for l in /dev/disk/by-id/*; do
    [[ -e $l && $l != *-part* ]] || continue
    [[ "$(readlink -f "$l")" == "$1" ]] && { printf '%s' "$l"; return; }
  done
  printf '%s' "$1"
}

declare -a SPARE=()
print_list() {
  local i n=0
  SPARE=()
  printf '\n  %-3s %-14s %9s  %-38s %s\n' "#" "DEVICE" "SIZE" "MODEL / SERIAL / BUS" "STATUS" >&2
  for i in "${!D_PATH[@]}"; do
    if [[ -z ${D_WHY[$i]} ]]; then
      n=$((n + 1)); SPARE+=("$i")
      printf '  %-3s %-14s %9s  %-38.38s %s\n' "$n" "${D_PATH[$i]}" "$(human "${D_SIZE[$i]}")" "${D_DESC[$i]}" "SPARE" >&2
    else
      printf '  %-3s %-14s %9s  %-38.38s not spare: %s\n' "-" "${D_PATH[$i]}" "$(human "${D_SIZE[$i]}")" "${D_DESC[$i]}" "${D_WHY[$i]}" >&2
    fi
  done
  ((${#D_PATH[@]})) || printf '  (no disks found)\n' >&2
  echo >&2
}

# ------------------------------------------------------------------ where would the key live?

# Prints "encrypted:<device>", "plain:<device>" or "unknown:<source>" for the filesystem that
# holds KEYS_DIR. Walks the device's parents (lsblk -s), so LUKS under LVM, RAID or a
# partition is found as well as LUKS directly under the filesystem.
keystore_state() {
  local dir=$KEYS_DIR src types
  while [[ ! -d $dir && $dir != / ]]; do dir="$(dirname "$dir")"; done
  src="$(findmnt -nvo SOURCE -T "$dir" 2>/dev/null || true)"
  if [[ -z $src || ! -b $src ]]; then printf 'unknown:%s' "${src:-?}"; return; fi
  types=$'\n'"$(lsblk -snro TYPE "$src" 2>/dev/null || true)"$'\n'
  if [[ $types == *$'\n'crypt$'\n'* ]]; then printf 'encrypted:%s' "$src"; else printf 'plain:%s' "$src"; fi
}

keystore_summary() {
  local ks; ks="$(keystore_state)"
  case "$ks" in
    encrypted:*) printf '%s is on %s, which is LUKS-encrypted' "$KEYS_DIR" "${ks#*:}" ;;
    plain:*) printf '%s is on %s, which is NOT encrypted' "$KEYS_DIR" "${ks#*:}" ;;
    *) printf 'could not tell whether %s (on %s) is encrypted' "$KEYS_DIR" "${ks#*:}" ;;
  esac
}

warn_plain_keystore() {
  cat >&2 <<EOF

  WARNING: the key would be stored where it is not protected by encryption.
    $(keystore_summary).

  Anyone who has this machine, or just its OS disk, could read the key and unlock the data disk.
  What encryption still gives you then: the data disk ON ITS OWN is unreadable, which helps if
  it is removed, stolen without the OS disk, returned under warranty or thrown away.
  Peergos already encrypts file contents before they reach this server, so LUKS mainly adds
  protection for what the server stores itself (its config, databases and keys).
  To protect against someone taking the whole machine, the OS disk needs encrypting too.

EOF
}

# Decide whether to encrypt, check the key store, and gather a recovery passphrase.
decide_encryption() {
  if [[ -z $ENCRYPT ]]; then
    if [[ -t 0 ]]; then
      echo >&2
      echo "  Optional: encrypt the data disk with LUKS. The key is kept on the OS disk so it unlocks at boot." >&2
      echo "  Key storage: $(keystore_summary)." >&2
      if yesno "Encrypt the data disk?" N; then ENCRYPT=1; else ENCRYPT=0; fi
    else
      ENCRYPT=0
    fi
  fi
  ((ENCRYPT)) || return 0

  need_tools cryptsetup
  need_crypttab_support
  [[ -e $KEYFILE ]] && die "A key file already exists at $KEYFILE (from an earlier data disk?). It may be the only way to read that disk, so it is never overwritten. Move it somewhere safe first."
  [[ -e /dev/mapper/$MAPPER ]] && die "/dev/mapper/$MAPPER already exists. Close it first (cryptsetup close $MAPPER) if it is not in use."
  if awk -v n="$MAPPER" '!/^[[:space:]]*#/ && $1 == n { f = 1 } END { exit !f }' "$CRYPTTAB" 2>/dev/null; then
    die "$CRYPTTAB already has an entry named $MAPPER. Refusing to add a second one."
  fi

  case "$(keystore_state)" in
    encrypted:*) log "Key storage: $(keystore_summary). Good." ;;
    *)
      warn_plain_keystore
      if ((ALLOW_PLAIN_KEYSTORE)); then
        log "Continuing because --allow-unencrypted-keystore was given."
      elif [[ -t 0 ]]; then
        yesno "Store the key on this unencrypted OS disk anyway?" N || die "Nothing was changed. Re-run with --no-encrypt, or encrypt the OS disk first."
      else
        die "Nothing was changed. The key store is not encrypted; add --allow-unencrypted-keystore to accept that."
      fi
      ;;
  esac

  if [[ -n $RECOVERY_FILE ]]; then
    [[ -r $RECOVERY_FILE ]] || die "Cannot read $RECOVERY_FILE"
    RECOVERY="$(<"$RECOVERY_FILE")"   # trailing newline stripped, as it would be when typed
  elif ((!DRY)) && [[ -t 0 ]]; then
    cat >&2 <<EOF

  A recovery passphrase is a second way to unlock the disk. Without one, the key file on the
  OS disk is the ONLY key: if the OS disk dies or is reinstalled, the data disk can never be
  read again. Keep the passphrase somewhere safe away from this machine.

EOF
    if yesno "Add a recovery passphrase? (strongly recommended)" Y; then
      local p1 p2
      while true; do
        read -rsp "Recovery passphrase (at least $MIN_PASSPHRASE characters): " p1; echo >&2
        if ((${#p1} < MIN_PASSPHRASE)); then echo "  Too short." >&2; continue; fi
        read -rsp "Repeat it: " p2; echo >&2
        [[ $p1 == "$p2" ]] && break
        echo "  They did not match. Try again." >&2
      done
      RECOVERY=$p1
    fi
  fi
  if [[ -n $RECOVERY ]] && ((${#RECOVERY} < MIN_PASSPHRASE)); then die "The recovery passphrase must be at least $MIN_PASSPHRASE characters"; fi
  if [[ -z $RECOVERY ]] && ((!DRY)); then
    log "WARNING: no recovery passphrase. Copy $KEYFILE somewhere safe OFF this machine once attached, or the data is lost with the OS disk."
  fi
}

# ------------------------------------------------------------------ current state

state_get() { [[ -r $STATE ]] && (source "$STATE"; printf '%s' "${!1:-}") || true; }
attached_uuid() { state_get UUID; }
mounted_source() { findmnt -n -o SOURCE --mountpoint "$PEERGOS_PATH" 2>/dev/null || true; }
mounted_uuid() {
  local src; src="$(mounted_source)"
  [[ -n $src ]] && blkid -s UUID -o value "$src" 2>/dev/null || true
}
fstab_has_entry() { awk -v p="$PEERGOS_PATH" '!/^[[:space:]]*#/ && $2 == p { found = 1 } END { exit !found }' "$FSTAB"; }
data_bytes() { if [[ -d $1 ]]; then du -sb --exclude=lost+found "$1" | cut -f1; else echo 0; fi; }

# ------------------------------------------------------------------ service, copy, tab-file helpers

STOPPED=0
stop_service() {
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    log "Stopping $SERVICE_NAME"; systemctl stop "$SERVICE_NAME"; STOPPED=1
  fi
}
start_again() {
  ((STOPPED)) || return 0
  log "Starting $SERVICE_NAME"
  systemctl start "$SERVICE_NAME" || log "COULD NOT start $SERVICE_NAME. Check: journalctl -u $SERVICE_NAME -e"
  STOPPED=0
}

copy_and_verify() { # <src> <dst>  copy, then prove nothing differs
  local -a opts=(-aHAX --numeric-ids --exclude=/lost+found) check
  log "Copying $1 -> $2"
  rsync "${opts[@]}" "$1/" "$2/"
  check=("${opts[@]}" --dry-run --delete --itemize-changes)
  ((CHECKSUM)) && check+=(--checksum)
  local diffs; diffs="$(rsync "${check[@]}" "$1/" "$2/")"
  if [[ -n $diffs ]]; then
    printf '%s\n' "$diffs" | head -n 20 >&2
    die "Copy verification failed: the copy differs from the original (first differences above)"
  fi
  log "Copy verified ($( ((CHECKSUM)) && echo checksums || echo 'sizes and timestamps'))"
}

backup_file() { # <file> -> prints backup path
  local b
  install -d -m 700 "$STATE_DIR/backups/files"
  b="$STATE_DIR/backups/files/$(basename "$1").$(timestamp)"
  cp -a -- "$1" "$b"
  printf '%s' "$b"
}
replace_file() { # <target> <new-content-file>  atomic swap preserving ownership and mode
  local tmp; tmp="$(mktemp "$1.XXXXXX")"
  cat "$2" >"$tmp"
  chmod --reference="$1" "$tmp"; chown --reference="$1" "$tmp"
  mv -f "$tmp" "$1"
}
append_managed() { # <tab-file> <line>  append the marker comment and line, keeping a newline before
  cp "$1" "$work/tab.new"
  if [[ -s $1 && $(tail -c1 "$1" | wc -l) -eq 0 ]]; then echo >>"$work/tab.new"; fi
  printf '%s\n%s\n' "$MARKER" "$2" >>"$work/tab.new"
  replace_file "$1" "$work/tab.new"
}
remove_managed() { # <tab-file> <field1> <field2>  drop the marker and the line whose first two fields match
  awk -v m="$MARKER" -v a="$2" -v b="$3" '$0 == m { next } $1 == a && $2 == b { next } { print }' "$1" >"$work/tab.new"
  replace_file "$1" "$work/tab.new"
}

FSTAB_BAK=""
fstab_add() { # <uuid>
  local line="UUID=$1 $PEERGOS_PATH ext4 $MOUNT_OPTS 0 2"
  printf '%s\n' "$line" >"$work/one.tab"
  if ! findmnt --verify --tab-file "$work/one.tab" >"$work/verify.log" 2>&1; then
    sed 's/^/  findmnt: /' "$work/verify.log" >&2
    die "The new fstab entry failed verification"
  fi
  FSTAB_BAK="$(backup_file "$FSTAB")"
  append_managed "$FSTAB" "$line"
  log "Added to $FSTAB: $line   (backup: $FSTAB_BAK)"
}
fstab_remove() { # <uuid>
  FSTAB_BAK="$(backup_file "$FSTAB")"
  remove_managed "$FSTAB" "UUID=$1" "$PEERGOS_PATH"
  log "Removed the data-disk entry from $FSTAB   (backup: $FSTAB_BAK)"
}

CRYPTTAB_BAK="" CRYPTTAB_MADE=0
crypttab_add() { # <luks-uuid>
  local line="$MAPPER UUID=$1 $KEYFILE $CRYPT_OPTS"
  if [[ -e $CRYPTTAB ]]; then
    CRYPTTAB_BAK="$(backup_file "$CRYPTTAB")"
  else
    install -m 644 /dev/null "$CRYPTTAB"; CRYPTTAB_MADE=1
  fi
  append_managed "$CRYPTTAB" "$line"
  log "Added to $CRYPTTAB: $line"
}
crypttab_remove() { # <luks-uuid>
  [[ -e $CRYPTTAB ]] || return 0
  CRYPTTAB_BAK="$(backup_file "$CRYPTTAB")"
  remove_managed "$CRYPTTAB" "$MAPPER" "UUID=$1"
  log "Removed the data-disk entry from $CRYPTTAB   (backup: $CRYPTTAB_BAK)"
  # If attach created the file and nothing else has been added since, remove it again.
  if [[ "$(state_get CRYPTTAB_CREATED)" == 1 && -z "$(tr -d '[:space:]' <"$CRYPTTAB")" ]]; then
    rm -f "$CRYPTTAB"; log "Removed $CRYPTTAB (attach had created it)"
  fi
}
restore_crypttab() {
  if [[ -n $CRYPTTAB_BAK ]]; then cp -a -- "$CRYPTTAB_BAK" "$CRYPTTAB"; log "Restored $CRYPTTAB"
  elif ((CRYPTTAB_MADE)); then rm -f "$CRYPTTAB"; fi
}

# Keys are never deleted: one put aside here may be the only way to read a disk.
set_key_aside() { # <reason>
  [[ -e $KEYFILE ]] || return 0
  local dest
  install -d -m 700 "$STATE_DIR/backups/keys"
  dest="$STATE_DIR/backups/keys/$(basename "$KEYFILE").$(timestamp)-$1"
  mv -- "$KEYFILE" "$dest"
  log "Key file moved to $dest (kept: it unlocks that disk)"
}

write_dropin() {
  install -d -m 755 "$(dirname "$DROPIN")"
  printf '# Managed by peergos-manager (setup-data-disk.sh).\n# Peergos must never start on the bare mount point if the data disk is missing.\n[Unit]\nRequiresMountsFor=%s\n' \
    "$PEERGOS_PATH" >"$work/dropin.conf"
  write_if_changed "$work/dropin.conf" "$DROPIN" || true
}

# ------------------------------------------------------------------ modes

do_list() {
  need_tools lsblk jq wipefs numfmt
  scan_disks
  print_list
  if ((${#SPARE[@]})); then
    log "${#SPARE[@]} spare disk(s). Attach one with: sudo $0"
  else
    log "No spare disks. A disk must be completely blank to be offered; wipe one yourself with 'wipefs -a /dev/X' only if you are sure."
  fi
  log "If you choose encryption, the key would be stored in $KEYS_DIR: $(keystore_summary)."
}

do_status() {
  local uuid; uuid="$(attached_uuid)"
  if [[ -z $uuid ]]; then
    log "No data disk attached. $PEERGOS_PATH lives on $(df --output=source "$(dirname "$PEERGOS_PATH")" | tail -n1)."
    return 0
  fi
  log "Data disk attached on $(state_get ATTACHED): $(state_get DEVICE_ID) (filesystem UUID $uuid)"
  if [[ "$(state_get ENCRYPTED)" == 1 ]]; then
    log "Encryption: LUKS2 (UUID $(state_get LUKS_UUID)), unlocked as /dev/mapper/$(state_get MAPPER) with $(state_get KEYFILE)"
    [[ -r "$(state_get KEYFILE)" ]] || log "WARNING: the key file $(state_get KEYFILE) is missing, so the disk will not unlock at boot"
    log "Key storage: $(keystore_summary)"
    log "Recovery passphrase: $( [[ "$(state_get RECOVERY)" == 1 ]] && echo yes || echo 'NO. Keep a copy of the key file off this machine')"
    log "LUKS header backup: $(state_get HEADER_BACKUP)"
  else
    log "Encryption: none"
  fi
  if [[ "$(mounted_uuid)" == "$uuid" ]]; then
    findmnt -o SOURCE,FSTYPE,SIZE,USED,AVAIL,USE% --mountpoint "$PEERGOS_PATH" >&2
  else
    log "WARNING: it is NOT mounted at $PEERGOS_PATH, so $SERVICE_NAME will refuse to start. Is the disk connected? Try: sudo mount $PEERGOS_PATH"
  fi
  if [[ -f $DROPIN ]]; then log "Start guard: $DROPIN"; else log "WARNING: start guard $DROPIN is missing"; fi
  local prev; prev="$(state_get PREVIOUS_DIR)"
  if [[ -n $prev && -d $prev ]]; then log "Pre-disk copy still on the system disk: $prev ($(human "$(data_bytes "$prev")")). Delete it when you are happy."; fi
}

# ---- attach
STAGE="" STAGED=0 MOVED="" MADE_MP=0 IMMUTABLE=0 MOUNTED=0 DROPIN_MADE=0 UNITS_CHANGED=0 DONE=0 DEV=""
KEY_MADE=0 OPENED=0
cleanup_attach() {
  rm -rf "$work"
  ((DONE)) && return 0
  log "Attach did not complete. Restoring the previous state."
  if ((STAGED)); then umount "$STAGE" || true; fi
  [[ -n $STAGE ]] && rmdir "$STAGE" 2>/dev/null || true
  if ((DROPIN_MADE)); then rm -f "$DROPIN"; rmdir "$(dirname "$DROPIN")" 2>/dev/null || true; fi
  if ((MOUNTED)); then umount "$PEERGOS_PATH" || log "COULD NOT unmount $PEERGOS_PATH"; fi
  if [[ -n $FSTAB_BAK ]]; then cp -a -- "$FSTAB_BAK" "$FSTAB"; log "Restored $FSTAB"; fi
  if ((OPENED)); then cryptsetup close "$MAPPER" || log "COULD NOT close /dev/mapper/$MAPPER"; fi
  restore_crypttab
  if ((KEY_MADE)); then set_key_aside unused-after-failed-attach || true; fi
  if ((IMMUTABLE)); then chattr -i "$PEERGOS_PATH" || true; fi
  if ((MADE_MP)); then rmdir "$PEERGOS_PATH" || log "COULD NOT remove the new mount point $PEERGOS_PATH"; fi
  if [[ -n $MOVED ]]; then mv -- "$MOVED" "$PEERGOS_PATH" && log "Restored $PEERGOS_PATH"; fi
  if ((UNITS_CHANGED)); then systemctl daemon-reload || true; fi
  start_again
  [[ -n $DEV ]] && log "The original data is back in place. $DEV was left formatted but unused. It is no longer blank, so to offer it again: sudo wipefs -a $DEV"
}

do_attach() {
  need_tools lsblk jq wipefs numfmt sfdisk mkfs.ext4 blkid findmnt rsync udevadm du
  local uuid; uuid="$(attached_uuid)"
  if [[ -n $uuid ]]; then
    if [[ "$(mounted_uuid)" == "$uuid" ]]; then log "A data disk (UUID $uuid) is already attached at $PEERGOS_PATH. Nothing to do."; exit 0; fi
    die "A data disk (UUID $uuid) is recorded as attached but is not mounted at $PEERGOS_PATH. Reconnect it or run: sudo mount $PEERGOS_PATH   (see --status)"
  fi
  [[ -z "$(mounted_source)" ]] || die "$PEERGOS_PATH is already a mount point ($(mounted_source)) not managed by this script. Refusing to touch it."
  ! fstab_has_entry || die "$FSTAB already has an entry for $PEERGOS_PATH. Refusing to add a second one."

  scan_disks
  local i idx=-1 n
  if [[ -n $DEVICE ]]; then
    local want; want="$(readlink -f "$DEVICE")"
    for i in "${!D_PATH[@]}"; do [[ ${D_PATH[$i]} == "$want" ]] && idx=$i; done
    ((idx >= 0)) || die "$DEVICE is not a whole disk (see --list)"
    [[ -z ${D_WHY[$idx]} ]] || die "$DEVICE is not spare: ${D_WHY[$idx]}"
  else
    [[ -t 0 ]] || die "No terminal to choose on. Use: --device /dev/disk/by-id/... --confirm NAME  (see --list)"
    print_list
    ((${#SPARE[@]})) || die "No spare disks found. Nothing was changed."
    while true; do
      read -rp "Choose a disk number for Peergos data (q to quit): " n
      [[ $n == q ]] && { log "Nothing was changed."; exit 0; }
      if [[ $n =~ ^[0-9]+$ ]] && ((n >= 1 && n <= ${#SPARE[@]})); then idx=${SPARE[$((n - 1))]}; break; fi
      echo "  Enter a number from 1 to ${#SPARE[@]}."
    done
  fi
  DEV="${D_PATH[$idx]}"
  local kname="${D_KNAME[$idx]}" size="${D_SIZE[$idx]}" id; id="$(by_id "$DEV")"

  local need; need="$(data_bytes "$PEERGOS_PATH")"
  ((need + MARGIN < size)) || die "$DEV ($(human "$size")) is too small for the existing data ($(human "$need")) plus 1 GiB headroom"

  decide_encryption
  local enc_line="none (plain ext4)"
  if ((ENCRYPT)); then
    enc_line="LUKS2, key $KEYFILE"$'\n'"                 key storage: $(keystore_summary)"$'\n'"                 recovery passphrase: $( [[ -n $RECOVERY ]] && echo yes || { ((DRY)) && echo 'asked when run for real' || echo NO; })"
  fi

  cat >&2 <<EOF

  Disk:          $DEV  ($id)
  Size:          $(human "$size")   ${D_DESC[$idx]}
  Will be:       ERASED, then GPT + one partition labelled $LABEL
  Encryption:    $enc_line
  Mounted at:    $PEERGOS_PATH  (fstab by UUID, nofail)
  Data to copy:  $(human "$need") from the current $PEERGOS_PATH
  Old data kept: $PEERGOS_PATH.pre-disk-<timestamp>  (delete it yourself when happy)
  Peergos:       stopped during the copy, started again afterwards
  Undo:          sudo $0 --detach

EOF
  if ((DRY)); then log "DRY RUN: nothing was changed."; exit 0; fi

  if [[ -n $CONFIRM ]]; then
    [[ $CONFIRM == "$kname" ]] || die "--confirm '$CONFIRM' does not match the disk name '$kname'. Nothing was changed."
  else
    [[ -t 0 ]] || die "Confirmation needed: add --confirm $kname"
    local ans; read -rp "Type the disk name '$kname' to ERASE it and use it for Peergos data: " ans
    [[ $ans == "$kname" ]] || die "Not confirmed. Nothing was changed."
  fi

  acquire_lock
  trap cleanup_attach EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP

  # 1. Partition. The disk was blank, so this destroys nothing.
  log "Partitioning $DEV"
  printf 'label: gpt\n,,L\n' | sfdisk --quiet "$DEV"
  udevadm settle 2>/dev/null || true
  local part=""
  for _ in {1..20}; do
    part="$(lsblk -nrpo NAME,TYPE "$DEV" | awk '$2 == "part" { print $1; exit }')"
    [[ -n $part && -b $part ]] && break
    sleep 0.5
  done
  [[ -n $part && -b $part ]] || die "The new partition on $DEV did not appear"

  # 2. Optional LUKS layer.
  local fsdev=$part luks_uuid="" header_bak=""
  if ((ENCRYPT)); then
    log "Creating key file $KEYFILE"
    install -d -m 700 "$KEYS_DIR"
    (umask 077; head -c 4096 /dev/urandom >"$KEYFILE"); KEY_MADE=1
    chmod 400 "$KEYFILE"
    log "Creating LUKS2 container on $part"
    cryptsetup luksFormat --batch-mode --type luks2 --label "$LABEL" --key-file "$KEYFILE" "$part"
    cryptsetup open --test-passphrase --key-file "$KEYFILE" "$part" || die "The new key file does not unlock $part"
    if [[ -n $RECOVERY ]]; then
      printf '%s' "$RECOVERY" | cryptsetup luksAddKey --batch-mode --key-file "$KEYFILE" "$part" /dev/stdin
      printf '%s' "$RECOVERY" | cryptsetup open --test-passphrase --key-file - "$part" ||
        die "The recovery passphrase does not unlock $part"
      log "Recovery passphrase added and tested"
    fi
    luks_uuid="$(cryptsetup luksUUID "$part")"
    install -d -m 700 "$STATE_DIR/backups"
    header_bak="$STATE_DIR/backups/luks-header-$luks_uuid.img"
    cryptsetup luksHeaderBackup "$part" --header-backup-file "$header_bak"
    chmod 400 "$header_bak"
    log "LUKS header backed up to $header_bak"
    cryptsetup open --key-file "$KEYFILE" "$part" "$MAPPER"; OPENED=1
    fsdev="/dev/mapper/$MAPPER"
    crypttab_add "$luks_uuid"
    fail_point after-luks
  fi

  log "Creating ext4 on $fsdev"
  mkfs.ext4 -q -F -L "$LABEL" -m 1 "$fsdev"
  udevadm settle 2>/dev/null || true
  local new_uuid; new_uuid="$(blkid -s UUID -o value "$fsdev")"
  [[ -n $new_uuid ]] || die "Could not read the filesystem UUID of $fsdev"
  fail_point after-mkfs

  # 3. Copy the data across with Peergos stopped.
  STAGE="$STATE_DIR/mnt-new"
  install -d -m 700 "$STAGE"
  mount "$fsdev" "$STAGE"; STAGED=1
  chown "$PEERGOS_USER:$PEERGOS_USER" "$STAGE"; chmod 750 "$STAGE"
  stop_service
  if [[ -d $PEERGOS_PATH ]]; then copy_and_verify "$PEERGOS_PATH" "$STAGE"; fi
  fail_point after-copy
  umount "$STAGE"; STAGED=0; rmdir "$STAGE"; STAGE=""

  # 4. Keep the old directory; create an immutable mount point in its place.
  if [[ -e $PEERGOS_PATH ]]; then
    MOVED="$PEERGOS_PATH.pre-disk-$(timestamp)"
    mv -- "$PEERGOS_PATH" "$MOVED"
    log "Previous data kept at $MOVED"
  fi
  install -d -m 755 "$PEERGOS_PATH"; MADE_MP=1
  if chattr +i "$PEERGOS_PATH" 2>/dev/null; then IMMUTABLE=1
  else log "Note: could not make the bare mount point immutable here; the systemd start guard still applies"; fi

  # 5. fstab, mount, start guard.
  fstab_add "$new_uuid"
  fail_point after-fstab
  systemctl daemon-reload; UNITS_CHANGED=1
  if ((ENCRYPT)) && [[ -d /run/systemd/generator && $SYSTEMD_DIR == /etc/systemd/system ]]; then
    [[ -e "/run/systemd/generator/systemd-cryptsetup@$(systemd-escape "$MAPPER").service" ]] ||
      log "WARNING: systemd did not generate an unlock unit for $MAPPER from $CRYPTTAB; check it before rebooting"
  fi
  mount -T "$FSTAB" "$PEERGOS_PATH"; MOUNTED=1
  [[ "$(mounted_uuid)" == "$new_uuid" ]] || die "$PEERGOS_PATH did not mount the new filesystem"
  write_dropin; DROPIN_MADE=1
  systemctl daemon-reload
  fail_point after-mount

  # 6. Record and finish.
  {
    printf 'UUID=%q\nDEVICE=%q\nDEVICE_ID=%q\nATTACHED=%q\nPREVIOUS_DIR=%q\n' "$new_uuid" "$DEV" "$id" "$(date -R)" "$MOVED"
    printf 'ENCRYPTED=%q\n' "$ENCRYPT"
    if ((ENCRYPT)); then
      printf 'LUKS_UUID=%q\nMAPPER=%q\nKEYFILE=%q\nHEADER_BACKUP=%q\nRECOVERY=%q\nCRYPTTAB_CREATED=%q\n' \
        "$luks_uuid" "$MAPPER" "$KEYFILE" "$header_bak" "$([[ -n $RECOVERY ]] && echo 1 || echo 0)" "$CRYPTTAB_MADE"
    fi
  } >"$STATE"
  DONE=1
  start_again
  log "Done. $PEERGOS_PATH is now on $id ($(human "$size"))$( ((ENCRYPT)) && echo ', LUKS-encrypted')."
  [[ -n $MOVED ]] && log "The old copy is still at $MOVED. Delete it once Peergos is happy: sudo rm -rf '$MOVED'"
  if ((ENCRYPT)); then
    log "Keep copies of $KEYFILE and $header_bak somewhere safe OFF this machine."
    [[ -n $RECOVERY ]] || log "There is NO recovery passphrase: without that key file the disk can never be read."
  fi
  log "Undo at any time: sudo $0 --detach"
}

# ---- detach
COPY="" UNMOUNTED=0 FSTAB_CHANGED=0 DROPIN_BAK="" MP_REMOVED=0 DUUID="" CLOSED=0
cleanup_detach() {
  rm -rf "$work"
  ((DONE)) && return 0
  log "Detach did not complete. Restoring the previous state."
  if ((MP_REMOVED)); then install -d -m 755 "$PEERGOS_PATH"; chattr +i "$PEERGOS_PATH" 2>/dev/null || true; fi
  if ((FSTAB_CHANGED)) && [[ -n $FSTAB_BAK ]]; then cp -a -- "$FSTAB_BAK" "$FSTAB"; log "Restored $FSTAB"; fi
  restore_crypttab
  if [[ -n $DROPIN_BAK ]]; then install -d -m 755 "$(dirname "$DROPIN")"; cp -a -- "$DROPIN_BAK" "$DROPIN"; fi
  systemctl daemon-reload || true
  if ((CLOSED)); then
    local luks_dev; luks_dev="$(blkid -U "$(state_get LUKS_UUID)" 2>/dev/null || true)"
    cryptsetup open --key-file "$(state_get KEYFILE)" "$luks_dev" "$(state_get MAPPER)" && log "Re-opened the encrypted disk" ||
      log "COULD NOT re-open the encrypted disk"
  fi
  if ((UNMOUNTED)); then mount -T "$FSTAB" "$PEERGOS_PATH" && log "Re-mounted the data disk" || log "COULD NOT re-mount $PEERGOS_PATH"; fi
  # The partial copy duplicates data that is still safely on the disk.
  [[ -n $COPY && -d $COPY ]] && rm -rf -- "$COPY"
  start_again
}

do_detach() {
  need_tools findmnt blkid rsync du
  DUUID="$(attached_uuid)"
  if [[ -z $DUUID ]]; then log "No data disk is attached. Nothing to do."; exit 0; fi
  [[ "$(mounted_uuid)" == "$DUUID" ]] || die "The data disk (UUID $DUUID) is not mounted at $PEERGOS_PATH, so its data cannot be copied back. Connect it and run: sudo mount $PEERGOS_PATH"
  local encrypted; encrypted="$(state_get ENCRYPTED)"
  [[ $encrypted == 1 ]] && need_tools cryptsetup

  local need avail parent; parent="$(dirname "$PEERGOS_PATH")"
  need="$(data_bytes "$PEERGOS_PATH")"
  avail="$(df -B1 --output=avail "$parent" | tail -n1 | tr -d ' ')"
  ((need + MARGIN < avail)) || die "Not enough room on the system disk: need $(human "$need") plus 1 GiB, have $(human "$avail")"

  cat >&2 <<EOF

  Copy back:     $(human "$need") from the data disk to the system disk ($parent)
  Then:          unmount$( [[ $encrypted == 1 ]] && echo ', lock the LUKS container') and remove the fstab$( [[ $encrypted == 1 ]] && echo ' and crypttab') entries and the start guard
  The disk:      left as it is, data intact (never wiped)$( [[ $encrypted == 1 ]] && printf '\n  The key:       kept, moved to %s/backups/keys/' "$STATE_DIR")
  Peergos:       stopped during the copy, started again afterwards

EOF
  if ((DRY)); then log "DRY RUN: nothing was changed."; exit 0; fi
  if ((!YES)); then
    [[ -t 0 ]] || die "Confirmation needed: add --yes"
    yesno "Detach the data disk?" N || { log "Nothing was changed."; exit 0; }
  fi

  acquire_lock
  trap cleanup_detach EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP

  stop_service
  COPY="$PEERGOS_PATH.from-disk-$(timestamp)"
  install -d -m 750 -o "$PEERGOS_USER" -g "$PEERGOS_USER" "$COPY"
  copy_and_verify "$PEERGOS_PATH" "$COPY"
  fail_point after-copy-back

  umount "$PEERGOS_PATH"; UNMOUNTED=1
  if [[ $encrypted == 1 ]]; then
    cryptsetup close "$(state_get MAPPER)"; CLOSED=1
    crypttab_remove "$(state_get LUKS_UUID)"
  fi
  fstab_remove "$DUUID"; FSTAB_CHANGED=1
  if [[ -f $DROPIN ]]; then
    DROPIN_BAK="$(backup_file "$DROPIN")"
    rm -f "$DROPIN"; rmdir "$(dirname "$DROPIN")" 2>/dev/null || true
  fi
  systemctl daemon-reload
  fail_point after-unmount

  chattr -i "$PEERGOS_PATH" 2>/dev/null || true
  rmdir "$PEERGOS_PATH"; MP_REMOVED=1
  mv -- "$COPY" "$PEERGOS_PATH"; COPY=""
  DONE=1
  [[ $encrypted == 1 ]] && { set_key_aside "detached-luks-$(state_get LUKS_UUID)" || true; }
  install -d -m 700 "$STATE_DIR/backups"
  mv -f -- "$STATE" "$STATE_DIR/backups/data-disk.state.$(timestamp)" || true
  start_again
  log "Detached. $PEERGOS_PATH is back on the system disk."
  log "The disk (filesystem UUID $DUUID) was not wiped and still holds a copy. To reuse it as a fresh data disk: sudo wipefs -a <disk>, then run this script again."
}

# ---- grow
# Expands the partition, optional LUKS container, and ext4 filesystem to fill the
# underlying block device after it has been enlarged externally (hypervisor resize,
# larger replacement disk). Peergos keeps running throughout — ext4 online resize
# is safe on a mounted filesystem.
do_grow() {
  need_tools lsblk blkid findmnt growpart resize2fs

  local uuid; uuid="$(attached_uuid)"
  [[ -n $uuid ]] || die "No data disk is attached. Nothing to grow."
  [[ "$(mounted_uuid)" == "$uuid" ]] || die "The data disk (UUID $uuid) is not mounted at $PEERGOS_PATH. Connect it and run: sudo mount $PEERGOS_PATH"

  local encrypted; encrypted="$(state_get ENCRYPTED)"
  [[ $encrypted == 1 ]] && need_tools cryptsetup

  # Work out the device chain: whole disk -> partition -> [mapper] -> filesystem
  local fsdev; fsdev="$(mounted_source)"
  [[ -n $fsdev && -b $fsdev ]] || die "Cannot determine the block device mounted at $PEERGOS_PATH"

  # The partition is either fsdev itself (plain) or the backing device of the dm device (LUKS).
  local part disk
  if [[ $encrypted == 1 ]]; then
    local mapper; mapper="$(state_get MAPPER)"
    part="$(cryptsetup status "$mapper" 2>/dev/null | awk '/device:/ {print $2}')" \
      || die "Cannot determine the partition backing /dev/mapper/$mapper"
  else
    part="$fsdev"
  fi
  [[ -b $part ]] || die "Partition $part is not a block device"

  # The whole disk is the parent of the partition.
  disk="$(lsblk -nrpo PKNAME "$part" 2>/dev/null | head -n1)"
  [[ -n $disk && -b /dev/$disk ]] || die "Cannot determine the parent disk of $part"
  disk="/dev/$disk"

  local partnr; partnr="$(lsblk -nrpo MAJ:MIN "$part" | cut -d: -f2)"
  # growpart needs the partition number, not the minor number — get it from the name.
  partnr="${part##*[!0-9]}"
  [[ $partnr =~ ^[0-9]+$ ]] || die "Cannot determine partition number from $part"

  local disk_size part_size fs_size avail_before avail_after
  disk_size="$(lsblk -nrbo SIZE "$disk" 2>/dev/null | head -n1)"
  part_size="$(lsblk -nrbo SIZE "$part" 2>/dev/null | head -n1)"
  fs_size="$(df -B1 --output=size "$PEERGOS_PATH" | tail -n1 | tr -d ' ')"
  avail_before="$(df -B1 --output=avail "$PEERGOS_PATH" | tail -n1 | tr -d ' ')"

  log "Disk:      $disk  ($(human "$disk_size"))"
  log "Partition: $part  ($(human "$part_size"))"
  if [[ $encrypted == 1 ]]; then
    log "LUKS:      /dev/mapper/$(state_get MAPPER)"
  fi
  log "Filesystem: ext4 at $PEERGOS_PATH  ($(human "$fs_size") total, $(human "$avail_before") free)"

  if ((disk_size <= part_size + 1024*1024)); then
    log "The partition already fills the disk. Nothing to do."
    log "If you have just resized the disk in your hypervisor, the OS may need a rescan first:"
    log "  echo 1 | sudo tee /sys/class/block/$(basename "$disk")/device/rescan"
    exit 0
  fi

  log "$(human $((disk_size - part_size))) of unallocated space available on $disk"

  if ((DRY)); then
    log "DRY RUN: would run:"
    log "  growpart $disk $partnr"
    [[ $encrypted == 1 ]] && log "  cryptsetup resize $(state_get MAPPER)"
    log "  resize2fs $fsdev"
    exit 0
  fi

  # 1. Grow the partition to fill the disk.
  log "Growing partition $part to fill $disk"
  growpart "$disk" "$partnr" || true   # growpart exits 1 if already full, which we checked above
  udevadm settle 2>/dev/null || true

  # 2. Grow the LUKS container if encrypted.
  if [[ $encrypted == 1 ]]; then
    local mapper; mapper="$(state_get MAPPER)"
    log "Resizing LUKS container /dev/mapper/$mapper"
    cryptsetup resize "$mapper"
  fi

  # 3. Grow the ext4 filesystem online (no unmount needed).
  log "Resizing ext4 filesystem at $PEERGOS_PATH (online, Peergos keeps running)"
  resize2fs "$fsdev"

  avail_after="$(df -B1 --output=avail "$PEERGOS_PATH" | tail -n1 | tr -d ' ')"
  log "Done. Free space: $(human "$avail_before") -> $(human "$avail_after") at $PEERGOS_PATH"
}

case "$MODE" in
  list) do_list ;;
  status) do_status ;;
  attach) do_attach ;;
  detach) do_detach ;;
  grow) do_grow ;;
esac
