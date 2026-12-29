# Dedicated data disk

Move Peergos data onto a spare disk so it lives apart from the OS. Optional and fully reversible.

## Finding spare disks

```bash
sudo /opt/peergos-manager/scripts/setup-data-disk.sh --list
```

Read-only. Lists every disk and marks it **SPARE** or explains why it is not:

```
  #   DEVICE              SIZE  MODEL / SERIAL / BUS                   STATUS
  1   /dev/sdb           128G   WDC WD20EFRX 1234ABCD sata             SPARE
  -   /dev/sda            32G   Samsung SSD 870 5678EFGH sata          not spare: has 3 partition(s)
```

A disk is only offered when it is completely unused: no partitions, no partition table, no filesystem/RAID/LVM signature, not mounted, not swap, not held by another device, not read-only, at least 1 GiB. Attaching **erases** the disk.

## Attaching a disk

```bash
sudo setup-data-disk.sh --dry-run    # see the plan without changing anything
sudo setup-data-disk.sh              # interactive: pick a disk, type its name to confirm
sudo setup-data-disk.sh --device /dev/disk/by-id/... --confirm sdb  # unattended
```

Confirmation requires **typing the disk name** (e.g. `sdb`) — a simple `y` is not accepted for something that erases a disk.

```mermaid
flowchart TD
    a(["setup-data-disk.sh"]) --> already{"already attached?"}
    already -->|yes| noop(["nothing to do"])
    already -->|no| pick["list disks, choose a SPARE one"]
    pick --> confirm{"disk name typed exactly?"}
    confirm -->|no| none(["nothing changed"])
    confirm -->|yes| fmt["GPT + one partition<br/>ext4 labelled peergos-data"]
    fmt --> stop["stop Peergos"]
    stop --> copy["copy data to new disk and verify"]
    copy --> keep["keep old dir as<br/>PEERGOS_PATH.pre-disk-TIMESTAMP"]
    keep --> mp["create immutable mount point"]
    mp --> fstab["add fstab entry by UUID (nofail)"]
    fstab --> mount["mount the disk"]
    mount --> guard["systemd RequiresMountsFor= drop-in"]
    guard --> start(["start Peergos"])
    copy -. "any failure" .-> rb["undo every step<br/>original data back in place"]
    fstab -. "any failure" .-> rb
    mount -. "any failure" .-> rb
    guard -. "any failure" .-> rb
```

Safety nets:

- **Verified copy.** Data is copied with `rsync` (permissions, ownership, ACLs, hard links preserved) and a second pass confirms nothing differs. Add `--checksum` to compare by file content.
- **Old data kept.** The original directory stays as `PEERGOS_PATH.pre-disk-TIMESTAMP`. Delete it yourself once you are happy.
- **Boot never hangs.** The fstab entry uses `nofail` and a 30-second timeout.
- **Peergos never starts on the bare directory.** A systemd `RequiresMountsFor=` drop-in refuses to start the service if the disk is missing. The bare mount point is also made immutable.
- **Full rollback.** Any failure before completion undoes every step. The disk is left formatted but unused.

## Growing the disk

After expanding the underlying block device in your hypervisor or storage system:

```bash
# If the OS has not yet seen the new size:
echo 1 | sudo tee /sys/class/block/sdb/device/rescan

# Preview:
sudo setup-data-disk.sh --grow --dry-run

# Do it (Peergos keeps running):
sudo setup-data-disk.sh --grow
```

The command grows the partition, then the LUKS container (if encrypted), then the ext4 filesystem online. Peergos keeps running throughout — ext4 online resize is safe on a mounted filesystem.

## Optional LUKS encryption

```bash
sudo setup-data-disk.sh --encrypt
```

```mermaid
flowchart TD
    q{"encrypt?"} -->|no| plain["ext4 on the partition"]
    q -->|yes| ks{"key store on<br/>encrypted OS disk?"}
    ks -->|"yes"| ok["carry on"]
    ks -->|"no, or unknown"| warn["explain limits"]
    warn --> accept{"accept?"}
    accept -->|no| stop(["nothing changed"])
    accept -->|yes| ok
    ok --> rec{"recovery passphrase?"}
    rec --> luks["key file + LUKS2 container<br/>+ recovery key slot + header backup"]
    luks --> tab["crypttab entry (nofail)"]
    tab --> ext4["ext4 inside the container"]
```

How it works:

- A random 4 KiB key file is created at `/etc/cryptsetup-keys.d/peergos-data.key` (mode `0400`, root only)
- The partition becomes a LUKS2 container unlocked by that key
- A `/etc/crypttab` entry (with `nofail`) unlocks it automatically at boot

### Is the OS disk encrypted?

The script checks whether the filesystem holding the key store is on a LUKS-encrypted device. If not, it warns you about what is and is not protected and requires explicit agreement (`--allow-unencrypted-keystore` for unattended runs).

Encryption with an unencrypted OS disk still protects the data disk **on its own** (useful if the disk is removed or returned under warranty), but anyone with the whole machine or just its OS disk can read the key.

### Do not lose the key

- **Recovery passphrase** (strongly recommended): goes in a second LUKS key slot, tested before the script continues. Use `--recovery-passphrase-file FILE` for unattended runs.
- **Header backup**: saved to `STATE_DIR/backups/luks-header-UUID.img`. A damaged header makes the disk unreadable even with the right key.
- **Keys are never deleted**: if attach fails or when you detach, the key file is moved to `backups/keys/` rather than removed.
- Copy both the key file and the header backup off the machine.

## Checking status

```bash
sudo setup-data-disk.sh --status
```

Shows the disk, free space, start guard, encryption state, key file location, recovery passphrase presence, and header backup path. `status.sh` also shows a one-line summary.

## Moving the data back

```bash
sudo setup-data-disk.sh --detach
```

```mermaid
flowchart LR
    s(["--detach"]) --> stop["stop Peergos"]
    stop --> copy["copy data back to system disk and verify"]
    copy --> um["unmount, remove fstab entry and start guard"]
    um --> swap["put copy in place at PEERGOS_PATH"]
    swap --> start(["start Peergos"])
    copy -. "any failure" .-> rb["remount, restore fstab and guard"]
    um -. "any failure" .-> rb
```

Detaching checks the system disk has room first. For an encrypted disk it also locks the container, removes the crypttab entry, and moves the key to `backups/keys/`. The data disk is **never wiped** — it keeps a copy of your data. To reuse it: `sudo wipefs -a /dev/sdX`, then attach again.

## Things to know

- Only one data disk is supported, formatted as ext4 (optionally inside LUKS2)
- Creating the LUKS container takes up to a minute (LUKS2 deliberately makes key derivation slow)
- `uninstall.sh` leaves the data disk mounted — run `--detach` first if you want it released
- A separate disk is not a backup. A failing disk still loses data.
