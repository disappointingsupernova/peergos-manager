#!/usr/bin/env bash
# Find spare disks and dedicate one to the Peergos data directory (PEERGOS_PATH). Reversible.
#   sudo setup-data-disk.sh --list      list every disk and why it is or is not spare (read-only)
#   sudo setup-data-disk.sh             choose a spare disk interactively, then attach it
#   sudo setup-data-disk.sh --device /dev/disk/by-id/... --confirm sdb
#                                       attach without prompts (--confirm must match the disk name)
#   sudo setup-data-disk.sh --dry-run   show what attaching would do, change nothing
#   sudo setup-data-disk.sh --status    show whether a data disk is attached
#   sudo setup-data-disk.sh --detach    copy the data back to the system disk and release the disk
#   --checksum         verify copies by checksum rather than size and mtime (slower, thorough)
#   --allow-removable  also offer removable disks (USB sticks, card readers)
#   --yes              do not ask before --detach (attach always needs the typed disk name)
#
# Attaching ERASES the chosen disk, so only disks that look completely unused are offered:
# no partitions or partition table, no filesystem / RAID / LVM signature, not mounted,
# not swap, not held by another device, not read-only, at least 1 GiB.
#
# Attach, with Peergos stopped:
#   GPT + one partition + ext4 (label peergos-data) -> copy the existing data -> verify the copy
#   -> keep the old directory as PEERGOS_PATH.pre-disk-<timestamp> -> fstab entry by UUID
#   (nofail, so a missing disk never blocks boot) -> mount -> systemd drop-in with
#   RequiresMountsFor= so Peergos cannot start on the bare mount point -> start Peergos.
# Any failure before the end puts everything back as it was (the disk is left formatted).
# --detach is the way back. It never wipes the disk.
set -euo pipefail
SCRIPT_NAME=setup-data-disk
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
require_root
load_config

# Overridable so the script can be tested without touching the real system files.
FSTAB="${FSTAB_FILE:-/etc/fstab}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
DROPIN="$SYSTEMD_DIR/$SERVICE_NAME.service.d/data-disk.conf"
STATE="$STATE_DIR/data-disk.state"
LABEL="peergos-data"
MARKER="# peergos-manager data disk for $PEERGOS_PATH (managed by setup-data-disk.sh)"
MOUNT_OPTS="defaults,noatime,nofail,x-systemd.device-timeout=30s"
MIN_BYTES=$((1024 ** 3))
MARGIN=$((1024 ** 3))
DISK_TYPES=" disk "
[[ ${PGM_ALLOW_LOOP:-} == 1 ]] && DISK_TYPES=" disk loop "   # test hook: loop devices as disks

MODE=attach DRY=0 DEVICE="" CONFIRM="" CHECKSUM=0 ALLOW_RM=0 YES=0
while (($#)); do
  case "$1" in
    --list) MODE=list ;;
    --status) MODE=status ;;
    --detach) MODE=detach ;;
    --dry-run) DRY=1 ;;
    --device) DEVICE="${2:?--device needs a path}"; shift ;;
    --confirm) CONFIRM="${2:?--confirm needs the disk name}"; shift ;;
    --checksum) CHECKSUM=1 ;;
    --allow-removable) ALLOW_RM=1 ;;
    --yes) YES=1 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done

# Test hook: make the script fail at a named step to exercise the rollback paths.
fail_point() { if [[ ${PGM_TEST_FAIL_AT:-} == "$1" ]]; then die "test failure injected at $1"; fi; }

human() { numfmt --to=iec --suffix=B "$1"; }

need_tools() {
  local t missing=()
  for t in "$@"; do command -v "$t" >/dev/null || missing+=("$t"); done
  ((${#missing[@]} == 0)) && return 0
  if [[ " ${missing[*]} " == *" rsync "* ]] && command -v apt-get >/dev/null && ((!DRY)) && [[ $MODE != list ]]; then
    log "Installing rsync"
    DEBIAN_FRONTEND=noninteractive apt-get install -y rsync >/dev/null
    need_tools "$@"; return
  fi
  die "Missing tools: ${missing[*]}"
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

# ------------------------------------------------------------------ current state

attached_uuid() { [[ -r $STATE ]] && (source "$STATE"; printf '%s' "${UUID:-}") || true; }
mounted_source() { findmnt -n -o SOURCE --mountpoint "$PEERGOS_PATH" 2>/dev/null || true; }
mounted_uuid() {
  local src; src="$(mounted_source)"
  [[ -n $src ]] && blkid -s UUID -o value "$src" 2>/dev/null || true
}
fstab_has_entry() { awk -v p="$PEERGOS_PATH" '!/^[[:space:]]*#/ && $2 == p { found = 1 } END { exit !found }' "$FSTAB"; }
data_bytes() { if [[ -d $1 ]]; then du -sb --exclude=lost+found "$1" | cut -f1; else echo 0; fi; }

# ------------------------------------------------------------------ service, copy, fstab helpers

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

FSTAB_BAK=""
backup_fstab() {
  install -d -m 700 "$STATE_DIR/backups/files"
  FSTAB_BAK="$STATE_DIR/backups/files/fstab.$(timestamp)"
  cp -a -- "$FSTAB" "$FSTAB_BAK"
}
replace_fstab() { # <new-content-file>  atomic swap preserving ownership and mode
  local tmp; tmp="$(mktemp "$FSTAB.XXXXXX")"
  cat "$1" >"$tmp"
  chmod --reference="$FSTAB" "$tmp"; chown --reference="$FSTAB" "$tmp"
  mv -f "$tmp" "$FSTAB"
}
fstab_add() { # <uuid>
  local line="UUID=$1 $PEERGOS_PATH ext4 $MOUNT_OPTS 0 2"
  printf '%s\n' "$line" >"$work/one.tab"
  if ! findmnt --verify --tab-file "$work/one.tab" >"$work/verify.log" 2>&1; then
    sed 's/^/  findmnt: /' "$work/verify.log" >&2
    die "The new fstab entry failed verification"
  fi
  backup_fstab
  cp "$FSTAB" "$work/fstab.new"
  if [[ -s $FSTAB && $(tail -c1 "$FSTAB" | wc -l) -eq 0 ]]; then echo >>"$work/fstab.new"; fi
  printf '%s\n%s\n' "$MARKER" "$line" >>"$work/fstab.new"
  replace_fstab "$work/fstab.new"
  log "Added to $FSTAB: $line   (backup: $FSTAB_BAK)"
}
fstab_remove() { # <uuid>
  backup_fstab
  awk -v m="$MARKER" -v s="UUID=$1" -v p="$PEERGOS_PATH" '$0 == m { next } $1 == s && $2 == p { next } { print }' \
    "$FSTAB" >"$work/fstab.new"
  replace_fstab "$work/fstab.new"
  log "Removed the data-disk entry from $FSTAB   (backup: $FSTAB_BAK)"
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
}

do_status() {
  local uuid; uuid="$(attached_uuid)"
  if [[ -z $uuid ]]; then
    log "No data disk attached. $PEERGOS_PATH lives on $(df --output=source "$(dirname "$PEERGOS_PATH")" | tail -n1)."
    return 0
  fi
  # shellcheck disable=SC1090
  (source "$STATE"; log "Data disk attached on ${ATTACHED:-?}: ${DEVICE_ID:-?} (UUID $UUID)")
  if [[ "$(mounted_uuid)" == "$uuid" ]]; then
    findmnt -o SOURCE,FSTYPE,SIZE,USED,AVAIL,USE% --mountpoint "$PEERGOS_PATH" >&2
  else
    log "WARNING: it is NOT mounted at $PEERGOS_PATH, so $SERVICE_NAME will refuse to start. Is the disk connected? Try: sudo mount $PEERGOS_PATH"
  fi
  [[ -f $DROPIN ]] && log "Start guard: $DROPIN" || log "WARNING: start guard $DROPIN is missing"
  local prev; prev="$(source "$STATE"; printf '%s' "${PREVIOUS_DIR:-}")"
  if [[ -n $prev && -d $prev ]]; then log "Pre-disk copy still on the system disk: $prev ($(human "$(data_bytes "$prev")")). Delete it when you are happy."; fi
}

# ---- attach
STAGE="" STAGED=0 MOVED="" MADE_MP=0 IMMUTABLE=0 MOUNTED=0 DROPIN_MADE=0 UNITS_CHANGED=0 DONE=0 DEV=""
cleanup_attach() {
  rm -rf "$work"
  ((DONE)) && return 0
  log "Attach did not complete. Restoring the previous state."
  if ((STAGED)); then umount "$STAGE" || true; fi
  [[ -n $STAGE ]] && rmdir "$STAGE" 2>/dev/null || true
  if ((DROPIN_MADE)); then rm -f "$DROPIN"; rmdir "$(dirname "$DROPIN")" 2>/dev/null || true; fi
  if ((MOUNTED)); then umount "$PEERGOS_PATH" || log "COULD NOT unmount $PEERGOS_PATH"; fi
  if [[ -n $FSTAB_BAK ]]; then cp -a -- "$FSTAB_BAK" "$FSTAB"; log "Restored $FSTAB"; fi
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

  cat >&2 <<EOF

  Disk:          $DEV  ($id)
  Size:          $(human "$size")   ${D_DESC[$idx]}
  Will be:       ERASED, then GPT + one ext4 partition labelled $LABEL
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

  # 1. Partition and format. The disk was blank, so this destroys nothing.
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
  log "Creating ext4 on $part"
  mkfs.ext4 -q -F -L "$LABEL" -m 1 "$part"
  udevadm settle 2>/dev/null || true
  local new_uuid; new_uuid="$(blkid -s UUID -o value "$part")"
  [[ -n $new_uuid ]] || die "Could not read the UUID of $part"
  fail_point after-mkfs

  # 2. Copy the data across with Peergos stopped.
  STAGE="$STATE_DIR/mnt-new"
  install -d -m 700 "$STAGE"
  mount "$part" "$STAGE"; STAGED=1
  chown "$PEERGOS_USER:$PEERGOS_USER" "$STAGE"; chmod 750 "$STAGE"
  stop_service
  if [[ -d $PEERGOS_PATH ]]; then copy_and_verify "$PEERGOS_PATH" "$STAGE"; fi
  fail_point after-copy
  umount "$STAGE"; STAGED=0; rmdir "$STAGE"; STAGE=""

  # 3. Keep the old directory; create an immutable mount point in its place.
  if [[ -e $PEERGOS_PATH ]]; then
    MOVED="$PEERGOS_PATH.pre-disk-$(timestamp)"
    mv -- "$PEERGOS_PATH" "$MOVED"
    log "Previous data kept at $MOVED"
  fi
  install -d -m 755 "$PEERGOS_PATH"; MADE_MP=1
  if chattr +i "$PEERGOS_PATH" 2>/dev/null; then IMMUTABLE=1
  else log "Note: could not make the bare mount point immutable here; the systemd start guard still applies"; fi

  # 4. fstab, mount, start guard.
  fstab_add "$new_uuid"
  fail_point after-fstab
  systemctl daemon-reload; UNITS_CHANGED=1
  mount -T "$FSTAB" "$PEERGOS_PATH"; MOUNTED=1
  [[ "$(mounted_uuid)" == "$new_uuid" ]] || die "$PEERGOS_PATH did not mount the new filesystem"
  write_dropin; DROPIN_MADE=1
  systemctl daemon-reload
  fail_point after-mount

  # 5. Record and finish.
  printf 'UUID=%q\nDEVICE=%q\nDEVICE_ID=%q\nATTACHED=%q\nPREVIOUS_DIR=%q\n' \
    "$new_uuid" "$DEV" "$id" "$(date -R)" "$MOVED" >"$STATE"
  DONE=1
  start_again
  log "Done. $PEERGOS_PATH is now on $id ($(human "$size"))."
  [[ -n $MOVED ]] && log "The old copy is still at $MOVED. Delete it once Peergos is happy: sudo rm -rf '$MOVED'"
  log "Undo at any time: sudo $0 --detach"
}

# ---- detach
COPY="" UNMOUNTED=0 FSTAB_CHANGED=0 DROPIN_BAK="" MP_REMOVED=0 DUUID=""
cleanup_detach() {
  rm -rf "$work"
  ((DONE)) && return 0
  log "Detach did not complete. Restoring the previous state."
  if ((MP_REMOVED)); then install -d -m 755 "$PEERGOS_PATH"; chattr +i "$PEERGOS_PATH" 2>/dev/null || true; fi
  if ((FSTAB_CHANGED)) && [[ -n $FSTAB_BAK ]]; then cp -a -- "$FSTAB_BAK" "$FSTAB"; log "Restored $FSTAB"; fi
  if [[ -n $DROPIN_BAK ]]; then install -d -m 755 "$(dirname "$DROPIN")"; cp -a -- "$DROPIN_BAK" "$DROPIN"; fi
  systemctl daemon-reload || true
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

  local need avail parent; parent="$(dirname "$PEERGOS_PATH")"
  need="$(data_bytes "$PEERGOS_PATH")"
  avail="$(df -B1 --output=avail "$parent" | tail -n1 | tr -d ' ')"
  ((need + MARGIN < avail)) || die "Not enough room on the system disk: need $(human "$need") plus 1 GiB, have $(human "$avail")"

  cat >&2 <<EOF

  Copy back:     $(human "$need") from the data disk to the system disk ($parent)
  Then:          unmount, remove the fstab entry and the start guard
  The disk:      left as it is, data intact (never wiped)
  Peergos:       stopped during the copy, started again afterwards

EOF
  if ((DRY)); then log "DRY RUN: nothing was changed."; exit 0; fi
  if ((!YES)); then
    [[ -t 0 ]] || die "Confirmation needed: add --yes"
    local a; read -rp "Detach the data disk? [y/N]: " a
    [[ $a =~ ^[Yy] ]] || { log "Nothing was changed."; exit 0; }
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
  fstab_remove "$DUUID"; FSTAB_CHANGED=1
  if [[ -f $DROPIN ]]; then
    install -d -m 700 "$STATE_DIR/backups/files"
    DROPIN_BAK="$STATE_DIR/backups/files/data-disk.conf.$(timestamp)"
    cp -a -- "$DROPIN" "$DROPIN_BAK"
    rm -f "$DROPIN"; rmdir "$(dirname "$DROPIN")" 2>/dev/null || true
  fi
  systemctl daemon-reload
  fail_point after-unmount

  chattr -i "$PEERGOS_PATH" 2>/dev/null || true
  rmdir "$PEERGOS_PATH"; MP_REMOVED=1
  mv -- "$COPY" "$PEERGOS_PATH"; COPY=""
  DONE=1
  install -d -m 700 "$STATE_DIR/backups"
  mv -f -- "$STATE" "$STATE_DIR/backups/data-disk.state.$(timestamp)" || true
  start_again
  log "Detached. $PEERGOS_PATH is back on the system disk."
  log "The disk (UUID $DUUID) was not wiped and still holds a copy. To reuse it as a fresh data disk: sudo wipefs -a <disk>, then run this script again."
}

case "$MODE" in
  list) do_list ;;
  status) do_status ;;
  attach) do_attach ;;
  detach) do_detach ;;
esac
