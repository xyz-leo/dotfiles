# Arch Linux Automated Install

Two-stage bash automation of the manual Arch Linux install documented in the README file — parametrized so the same scripts work
on both a VirtualBox VM and real hardware.

## What's here

| File | Runs where | Role |
|---|---|---|
| `config.sh` | sourced by both scripts | Every tunable: disk, partition sizes, hostname, user, locale, keymap, timezone, desktop environment |
| `archinstall.sh` | live ISO, as root | **Stage 1** — partitions, formats, mounts, pacstraps the base system, then hands off to stage 2 |
| `chroot-setup.sh` | inside `arch-chroot`, launched automatically by stage 1 | **Stage 2** — locale, hostname, users, sudo, bootloader, desktop environment, VM guest services |

You never run `chroot-setup.sh` by hand. `archinstall.sh` copies it (plus
`config.sh` and a throwaway passwords file) into the freshly-installed system
and executes it via `arch-chroot`, then deletes those temporary files once
it's done.

## Flow

```
Live ISO (root)
 └─ archinstall.sh
      ├─ sanity checks: root / internet
      ├─ prompt: minimal or desktop-environment install (Cinnamon/GNOME/KDE)
      ├─ prompt: locale/timezone (config values or pt_BR + São Paulo)
      ├─ prompt: BIOS or UEFI boot mode
      ├─ prompt: root filesystem, ext4 or btrfs
      ├─ prompt: separate /home partition? (ext4 only)
      ├─ detect disk, CPU vendor, virtualization
      ├─ prompt passwords + prompt: update keyrings? + print plan + confirm
      ├─ partition (parted) → format → [btrfs: create subvolumes] → mount
      ├─ (optional) refresh archlinux-keyring
      ├─ pacstrap: base + microcode + desktop + virt packages
      ├─ genfstab (btrfs: subvolid= stripped)
      └─ arch-chroot /mnt → chroot-setup.sh
              ├─ timezone, locale, keymap, hostname
              ├─ enable NetworkManager
              ├─ set passwords, create user, configure sudo
              ├─ btrfs only: snapper config, mount @vm, overlay initramfs,
              │    enable snapper-cleanup / grub-btrfsd / monthly scrub
              ├─ grub-install + grub-mkconfig
              ├─ enable display manager: LightDM/GDM/SDDM (if configured)
              └─ enable VM guest services (if detected)
 └─ unmount → done, reboot
```

## Requirements

- Booted from the Arch ISO
- Working internet connection in the live session
- Boot mode (BIOS/UEFI) is asked at runtime, not auto-detected — pick `1`
  (UEFI) only if this session is actually booted in UEFI mode
  (`/sys/firmware/efi/efivars` must exist), otherwise pick `0` (BIOS). The
  script warns but does not stop you if you pick UEFI without `efivars`
  present. Virtualization is still detected separately (`systemd-detect-virt`)
  purely to decide which guest-utils package/service to install (e.g.
  VirtualBox's `virtualbox-guest-utils`) — it no longer influences boot mode.

## Usage

1. Get the three files into the live environment. Most simple way is to git clone this repo (`git clone https://github.com/xyz-leo/dotfiles`).
   Or run a quick HTTP server on your host, then `curl` the files from the VM.

   If you will be running on the host, in this directory:
   ```bash
   python3 -m http.server 8000
   ```

   In the live VM:
   ```bash
   mkdir -p /root/archinstall && cd /root/archinstall
   for f in config.sh archinstall.sh chroot-setup.sh; do
     curl -O http://your_ip:8000/$f
   done
   chmod +x archinstall.sh chroot-setup.sh
   ```
   Replace `your_ip` with the host's address as seen from the VM:
   - **NAT** (VirtualBox default): `10.0.2.2`
   - **Bridged**: the host's real LAN IP (`ip addr` on the host)

1. Review/edit `config.sh` for this install.
2. `chmod +x archinstall.sh chroot-setup.sh`
3. `./archinstall.sh`
4. Answer the prompts as they come:
   - **Install type**: `0` for minimal (no desktop environment), `1`
     Cinnamon, `2` GNOME (full), `3` KDE Plasma (full). Defaults to whatever
     `DESKTOP_ENV` is set to in `config.sh`.
   - **Locale / timezone**: `0` (default) uses `LOCALE_LANG`,
     `LOCALE_REGIONAL` and `TIMEZONE` from `config.sh`; `1` uses the
     `ALT_*` preset (Brazilian Portuguese, `America/Sao_Paulo`); `2` keeps
     the system language (`LOCALE_LANG`, English) but uses pt_BR formats
     (date, currency, units…) and `America/Sao_Paulo`. Keymaps are not
     changed.
   - **Boot mode**: `0` for BIOS, `1` for UEFI (default). Pick based on how
     this session actually booted — UEFI only if `/sys/firmware/efi/efivars`
     exists.
   - **Root filesystem**: `0` ext4 (default), `1` btrfs. Defaults to
     whatever `ROOT_FS` is in `config.sh`. See [btrfs](#btrfs) below.
   - **Separate /home partition?** (ext4 only, skipped on btrfs): `y`/`N` (default No). If yes, also asks
     for the root partition size in GiB (default `ROOT_SIZE_MIB` from
     `config.sh`); `/home` takes all remaining space.
   - Root and user passwords.
   - **Update keyrings?**: defaults to No. Only answer `y` if a previous run
     failed with a package-signature error — usually means the ISO is old
     and its `archlinux-keyring` is stale.
5. Read the printed plan carefully, type `yes` to confirm — **this erases the
   target disk**.
6. When it prints "All done", `reboot`.

All of the above prompts are skipped entirely if `AUTO_CONFIRM=true` in
`config.sh` — the install then runs unattended using `config.sh`'s values
as-is (`DESKTOP_ENV` and `SEPARATE_HOME`/`ROOT_SIZE_MIB` untouched, keyring
not refreshed, boot mode defaults to UEFI).

## Key `config.sh` options

| Variable | Meaning |
|---|---|
| `DISK` | Empty = auto-detect if there's a single disk, otherwise you're prompted to pick one |
| `EFI_SIZE_MIB` | Fixed EFI System Partition size |
| `SWAP_MODE` | `auto` (sized from RAM) or `fixed` (uses `SWAP_SIZE_MIB`) |
| `ROOT_FS` | `ext4` or `btrfs` — default answer for the "Root filesystem" prompt |
| `SEPARATE_HOME` | `true` carves out a dedicated `/home` partition — default answer for the "separate /home?" prompt. Ignored on btrfs |
| `ROOT_SIZE_MIB` | Root partition size when `SEPARATE_HOME=true`; `/home` gets all remaining space |
| `HOSTNAME`, `USERNAME`, `USER_GROUPS` | System identity |
| `LOCALE_LANG` / `LOCALE_REGIONAL` | Base locale vs. regional categories (time/money/paper/etc.) |
| `TIMEZONE` | e.g. `UTC` |
| `ALT_LOCALE_LANG` / `ALT_LOCALE_REGIONAL` / `ALT_TIMEZONE` | Options `1`/`2` of the locale prompt (default `pt_BR.UTF-8`, `America/Sao_Paulo`) |
| `KEYMAP_CONSOLE` / `KEYMAP_X11_LAYOUT` / `KEYMAP_X11_MODEL` | TTY keymap vs. graphical (X11) keymap |
| `DESKTOP_ENV` | `cinnamon`, `gnome`, `kde`, or `none` (headless) — default answer for the install-type prompt |
| `BTRFS_MOUNT_OPTS` | Mount options for every btrfs subvolume (default `noatime,compress=zstd`) |
| `SNAPPER_NUMBER_LIMIT` | How many snapshots of `/` snapper keeps (default 10 ≈ last 5 pacman runs) |
| `BTRFS_VM_DIR` | Where the no-copy-on-write `@vm` subvolume is mounted (default VirtualBox's `~/VirtualBox VMs`) |
| `AUTO_CONFIRM` | `true` skips *all* prompts (install type, locale, boot mode, filesystem, separate /home, keyring update, confirmation) and runs unattended, defaulting to UEFI — use with care |

## btrfs

Choosing btrfs at the filesystem prompt gives one btrfs partition split into
**subvolumes** (they look like folders, but each can be mounted and
snapshotted on its own, and all share the partition's free space):

```
DISK
├─ ESP (FAT32, UEFI only) ───► /efi    only GRUB's own .efi file lives here
├─ swap
└─ btrfs
     ├─ @           ──► /        system — the ONLY subvolume snapshotted
     │    └─ boot/                kernel + initramfs + grub.cfg (inside @!)
     ├─ @home       ──► /home
     ├─ @log        ──► /var/log
     ├─ @pkg        ──► /var/cache/pacman/pkg
     ├─ @docker     ──► /var/lib/docker
     ├─ @vm         ──► ~/VirtualBox VMs   (copy-on-write disabled)
     └─ @snapshots  ──► /.snapshots        (visible symlink: /snapshots)
```

Why the ESP is at `/efi` and not `/boot`: the kernel (`/boot`) and its
modules (`/usr/lib/modules`) must always be the same version. With `/boot`
inside `@`, every snapshot contains both, so a rollback (or booting a
snapshot from GRUB) never ends up with a new kernel and old modules. On ext4
nothing changes: the ESP stays at `/boot`.

What runs on its own:

- **snap-pac**: every `pacman` transaction takes a *pre* and a *post*
  snapshot of `/`. Restore to *pre*; *post* exists so you can see what the
  transaction changed (`sudo snapper status 41..42`).
- **snapper-cleanup.timer**: keeps the newest `SNAPPER_NUMBER_LIMIT` (10).
  No hourly/daily snapshots.
- **grub-btrfsd**: adds each new snapshot to the GRUB menu ("Arch Linux
  snapshots" submenu).
- **btrfs-scrub@-.timer**: monthly check of every block against its checksum.

The initramfs uses the busybox hooks (`base udev … keymap consolefont …
grub-btrfs-overlayfs`) instead of Arch's default systemd ones: the
`grub-btrfs-overlayfs` hook — which puts a throwaway RAM layer over a
read-only snapshot so it can boot normally — only runs in the busybox
initramfs.

### Day to day

```bash
sudo snapper list                 # snapshots (numbers, pre/post pairs, dates)
sudo snapper status 41..42        # files changed between two snapshots
sudo snapper create -d "before X" # manual snapshot of /
sudo btrfs filesystem usage /     # real disk usage (df lies a bit on btrfs)
```

### Rolling back after a bad update

1. Reboot. In GRUB pick **Arch Linux snapshots** → the *pre* snapshot from
   before the bad update. It boots with a RAM overlay: it works normally, but
   nothing you change there survives a reboot.
2. Confirm things work, then make that snapshot the real `/`:
   ```bash
   DEV=$(findmnt -no SOURCE /home | sed 's/\[.*//')  # the btrfs partition
   sudo mount -o subvolid=5 "$DEV" /mnt             # top level: shows @, @home, ...
   sudo mv /mnt/@ /mnt/@broken
   sudo btrfs subvolume snapshot /mnt/@snapshots/<N>/snapshot /mnt/@
   sudo umount /mnt
   sudo reboot
   ```
   `<N>` is the snapshot number shown in GRUB / `snapper list`.
3. Once the restored system is fine, delete the broken one:
   ```bash
   sudo mount -o subvolid=5 "$DEV" /mnt
   sudo btrfs subvolume delete --recursive /mnt/@broken
   sudo umount /mnt
   ```

The kernel comes back together with everything else, since `/boot` is part
of `@`. `/home`, logs, package cache, Docker and VMs are untouched.

### Snapshotting /home (manual)

`/home` is not snapshotted automatically. To take one by hand:

```bash
DEV=$(findmnt -no SOURCE /home | sed 's/\[.*//')
sudo mount -o subvolid=5 "$DEV" /mnt
sudo btrfs subvolume snapshot -r /mnt/@home /mnt/@home-$(date +%F)
sudo umount /mnt
```

Restoring a single file: mount the top level the same way and copy it out of
`/mnt/@home-YYYY-MM-DD/...`. The `@vm` subvolume is separate, so VM images
are never inside these snapshots.

## Status

Verified end-to-end in a VirtualBox VM, both `DESKTOP_ENV=cinnamon` and
`DESKTOP_ENV=none`, both with and without the keyring-update prompt: boots
cleanly, no repeat of the initrd-hang issue seen during the manual install.

Not yet exercised: `ROOT_FS=btrfs` (UEFI and BIOS), the multi-disk selection prompt, `SWAP_MODE=fixed`,
`SEPARATE_HOME=true`, `DESKTOP_ENV=gnome`/`kde`, and real bare-metal
hardware.
