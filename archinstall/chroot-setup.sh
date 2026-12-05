#!/usr/bin/env bash
# Stage 2 — executed inside arch-chroot by archinstall.sh. Not meant to be run standalone.

set -euo pipefail

cd /root
source ./config.sh
source ./.archinstall_secrets

log() { echo -e "\n==> $*"; }
err() { echo "ERROR: $*" >&2; }

# Uncomments the locale in /etc/locale.gen if present and commented;
# appends it if missing entirely (covers locale.gen files that don't
# ship the entry commented out, e.g. minimal/custom base images).
enable_locale() {
  local locale="$1"
  if grep -qE "^${locale} UTF-8" /etc/locale.gen; then
    return
  elif grep -qE "^#${locale} UTF-8" /etc/locale.gen; then
    sed -i "s/^#${locale} UTF-8/${locale} UTF-8/" /etc/locale.gen
  else
    echo "${locale} UTF-8" >> /etc/locale.gen
  fi
}

log "Setting timezone"
ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
hwclock --systohc

log "Generating locale"
enable_locale "$LOCALE_LANG"
[[ "$LOCALE_REGIONAL" != "$LOCALE_LANG" ]] && enable_locale "$LOCALE_REGIONAL"
locale-gen

cat > /etc/locale.conf <<EOF
LANG=${LOCALE_LANG}
LC_TIME=${LOCALE_REGIONAL}
LC_MONETARY=${LOCALE_REGIONAL}
LC_PAPER=${LOCALE_REGIONAL}
LC_MEASUREMENT=${LOCALE_REGIONAL}
LC_NAME=${LOCALE_REGIONAL}
LC_ADDRESS=${LOCALE_REGIONAL}
LC_TELEPHONE=${LOCALE_REGIONAL}
EOF

log "Setting console keymap"
echo "KEYMAP=${KEYMAP_CONSOLE}" > /etc/vconsole.conf

log "Setting hostname"
echo "$HOSTNAME" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${HOSTNAME}.localdomain ${HOSTNAME}
EOF

log "Enabling NetworkManager"
systemctl enable NetworkManager

log "Setting root password"
echo "root:${ROOT_PASSWORD}" | chpasswd

log "Creating user $USERNAME"
useradd -m -G "$USER_GROUPS" -s /bin/bash "$USERNAME"
echo "${USERNAME}:${USER_PASSWORD}" | chpasswd

log "Configuring sudo for wheel group"
# Drop-in file instead of sed'ing /etc/sudoers directly: doesn't depend on
# matching an exact commented-out line, and is validated before being trusted.
if ! grep -qE '^[#@]includedir /etc/sudoers.d' /etc/sudoers; then
  echo "@includedir /etc/sudoers.d" >> /etc/sudoers
fi
echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/99-wheel
chmod 440 /etc/sudoers.d/99-wheel
if ! visudo -cf /etc/sudoers.d/99-wheel; then
  err "Generated sudoers drop-in failed validation; removing it."
  rm -f /etc/sudoers.d/99-wheel
  exit 1
fi

setup_snapper() {
  log "Configuring snapper for /"
  # snapper's create-config insists on creating /.snapshots itself as a
  # subvolume nested inside @. We want our top-level @snapshots there instead
  # (so snapshots aren't inside the thing being snapshotted and survive a
  # rollback of @), so: let snapper create its config, throw away the nested
  # subvolume it made, and mount @snapshots back in its place (via fstab).
  umount /.snapshots
  rmdir /.snapshots
  snapper --no-dbus -c root create-config /
  btrfs subvolume delete /.snapshots
  mkdir /.snapshots
  mount /.snapshots
  chmod 750 /.snapshots

  # Only snap-pac's pre/post pacman snapshots (no hourly timeline ones),
  # pruned down to the newest SNAPPER_NUMBER_LIMIT by snapper-cleanup.timer.
  snapper --no-dbus -c root set-config \
    "TIMELINE_CREATE=no" \
    "NUMBER_LIMIT=${SNAPPER_NUMBER_LIMIT}"

  # snapper hardcodes the hidden /.snapshots; this is the visible way in.
  ln -sfn /.snapshots /snapshots
}

setup_vm_subvolume() {
  log "Mounting @vm at $BTRFS_VM_DIR"
  local uuid
  uuid=$(blkid -s UUID -o value "$ROOT_PART")
  mkdir -p "$BTRFS_VM_DIR"
  mount -o "${BTRFS_MOUNT_OPTS},subvol=/@vm" "$ROOT_PART" "$BTRFS_VM_DIR"
  # The subvolume's own root dir is what's visible once mounted, so it's the
  # one that must belong to the user ("user:" = user's login group).
  chown "${USERNAME}:" "$BTRFS_VM_DIR"
  # fstab separates fields by whitespace: spaces in the path become \040.
  printf 'UUID=%s\t%s\tbtrfs\t%s,subvol=/@vm\t0 0\n' \
    "$uuid" "${BTRFS_VM_DIR// /\\040}" "$BTRFS_MOUNT_OPTS" >> /etc/fstab
}

setup_overlay_initramfs() {
  log "Switching initramfs to the busybox (udev) hooks + grub-btrfs-overlayfs"
  # Snapshots are read-only; booting one from the GRUB menu needs a writable
  # layer on top (kept in RAM, discarded on reboot) or most services fail.
  # grub-btrfs-overlayfs provides that, but it is a busybox-style hook that
  # the default systemd-based initramfs never runs -- so swap systemd ->
  # udev and sd-vconsole -> keymap consolefont (their busybox equivalents)
  # and append the overlay hook. Only the HOOKS= line is touched.
  sed -i -E '/^HOOKS=/{
    s/\bsystemd\b/udev/
    s/\bsd-vconsole\b/keymap consolefont/
    s/\)/ grub-btrfs-overlayfs)/
  }' /etc/mkinitcpio.conf
  grep -E '^HOOKS=' /etc/mkinitcpio.conf
  mkinitcpio -P
}

if [[ "$ROOT_FS" == "btrfs" ]]; then
  setup_snapper
  setup_vm_subvolume
  setup_overlay_initramfs

  log "Enabling snapper cleanup, grub-btrfsd and monthly scrub"
  # btrfs-scrub@-.timer: "-" is the systemd-escaped form of "/".
  systemctl enable snapper-cleanup.timer grub-btrfsd.service btrfs-scrub@-.timer
fi

log "Installing GRUB ($BOOT_MODE)"
if [[ "$BOOT_MODE" == "uefi" ]]; then
  # ESP_DIR is /boot on ext4 and /efi on btrfs (see prompt_filesystem).
  if ! grub-install --target=x86_64-efi --efi-directory="$ESP_DIR" --bootloader-id=GRUB; then
    log "Standard GRUB install failed, retrying with --removable (NVRAM likely unavailable, e.g. some VM firmwares)"
    grub-install --target=x86_64-efi --efi-directory="$ESP_DIR" --bootloader-id=GRUB --removable
  fi
else
  grub-install --target=i386-pc "$DISK"
fi
grub-mkconfig -o /boot/grub/grub.cfg

if [[ "$DESKTOP_ENV" != "none" ]]; then
  case "$DESKTOP_ENV" in
    cinnamon) display_manager="lightdm" ;;
    gnome)    display_manager="gdm" ;;
    kde)      display_manager="sddm" ;;
    *) err "Unknown DESKTOP_ENV: $DESKTOP_ENV"; exit 1 ;;
  esac

  log "Enabling $display_manager"
  systemctl enable "$display_manager"

  # Read by both X11 sessions and Wayland compositors (via systemd-localed),
  # so this applies regardless of which DE/session type is in use.
  mkdir -p /etc/X11/xorg.conf.d
  cat > /etc/X11/xorg.conf.d/00-keyboard.conf <<EOF
Section "InputClass"
    Identifier "system-keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout" "${KEYMAP_X11_LAYOUT}"
    Option "XkbModel" "${KEYMAP_X11_MODEL}"
EndSection
EOF
fi

case "$DETECTED_VIRT" in
  oracle)
    log "Enabling VirtualBox guest services"
    systemctl enable vboxservice
    ;;
  kvm|qemu)
    log "Enabling QEMU guest agent"
    systemctl enable qemu-guest-agent
    ;;
esac

write_install_info() {
  # Machine-readable record of the install choices: system_check.sh reads it
  # to know what to expect. %q quotes values safely (e.g. spaces in paths).
  {
    printf '# Written by dotfiles/archinstall. Read by ~/system_check.sh.\n'
    printf '%s=%q\n' \
      INSTALL_DATE "$(date +%F)" \
      ROOT_FS "$ROOT_FS" BOOT_MODE "$BOOT_MODE" ESP_DIR "$ESP_DIR" \
      DISK "$DISK" EFI_PART "$EFI_PART" SWAP_PART "$SWAP_PART" \
      ROOT_PART "$ROOT_PART" HOME_PART "$HOME_PART" \
      HOSTNAME "$HOSTNAME" USERNAME "$USERNAME" USER_GROUPS "$USER_GROUPS" \
      LOCALE_LANG "$LOCALE_LANG" LOCALE_REGIONAL "$LOCALE_REGIONAL" \
      TIMEZONE "$TIMEZONE" KEYMAP_CONSOLE "$KEYMAP_CONSOLE" \
      KEYMAP_X11_LAYOUT "$KEYMAP_X11_LAYOUT" KEYMAP_X11_MODEL "$KEYMAP_X11_MODEL" \
      DESKTOP_ENV "$DESKTOP_ENV" DETECTED_VIRT "$DETECTED_VIRT" \
      BTRFS_MOUNT_OPTS "$BTRFS_MOUNT_OPTS" BTRFS_VM_DIR "$BTRFS_VM_DIR" \
      SNAPPER_NUMBER_LIMIT "$SNAPPER_NUMBER_LIMIT"
  } > /etc/archinstall-info
  chmod 644 /etc/archinstall-info
}

part_row() {
  # "| /dev/sda1 | 1G | what | where |" -- size read from the device itself
  local dev="$1" what="$2" where="$3" size
  size=$(lsblk -dno SIZE "$dev" 2>/dev/null | tr -d ' ') || size=""
  echo "| \`$dev\` | ${size:-?} | $what | $where |"
}

write_summary() {
  local f="/home/${USERNAME}/system_summary.md"
  local dm="none"
  case "$DESKTOP_ENV" in cinnamon) dm=lightdm ;; gnome) dm=gdm ;; kde) dm=sddm ;; esac
  local efi_file=""
  if [[ "$BOOT_MODE" == "uefi" ]]; then
    efi_file=$(find "$ESP_DIR/EFI" -iname '*.efi' 2>/dev/null | head -1) || efi_file=""
  fi

  {
    cat <<EOF
# System summary

Installed on $(date +%F) by dotfiles/archinstall. To verify everything
below is in place, run:

\`\`\`bash
~/system_check.sh
\`\`\`

## Overview

| | |
|---|---|
| Hostname | \`$HOSTNAME\` |
| User | \`$USERNAME\` (groups: $USER_GROUPS — \`wheel\` = sudo) |
| Desktop | $DESKTOP_ENV (display manager: $dm) |
| Boot mode | $BOOT_MODE |
| Root filesystem | $ROOT_FS |
| Language (LANG) | \`$LOCALE_LANG\` |
| Formats (date, money, units) | \`$LOCALE_REGIONAL\` |
| Timezone | \`$TIMEZONE\` |
| Keyboard | console \`$KEYMAP_CONSOLE\`, graphical \`$KEYMAP_X11_LAYOUT\`/\`$KEYMAP_X11_MODEL\` |
| Virtualization | $DETECTED_VIRT |

## Disk (\`$DISK\`)

| Partition | Size | What | Mounted at |
|---|---|---|---|
EOF
    [[ "$BOOT_MODE" == "uefi" ]] && part_row "$EFI_PART" "ESP (FAT32): only GRUB's EFI file" "\`$ESP_DIR\`"
    part_row "$SWAP_PART" "swap" "—"
    if [[ "$ROOT_FS" == "btrfs" ]]; then
      part_row "$ROOT_PART" "btrfs, split into subvolumes (below)" "see below"
    else
      part_row "$ROOT_PART" "$ROOT_FS root" "\`/\`"
      [[ -n "$HOME_PART" ]] && part_row "$HOME_PART" "$ROOT_FS home" "\`/home\`"
    fi

    if [[ "$ROOT_FS" == "btrfs" ]]; then
      cat <<EOF

## btrfs subvolumes

Mount options: \`$BTRFS_MOUNT_OPTS\`. Only \`@\` is snapshotted, so a rollback
never touches the others.

| Subvolume | Mounted at | Snapshotted | Notes |
|---|---|---|---|
| \`@\` | \`/\` | yes | system, including \`/boot\` (kernel) |
| \`@home\` | \`/home\` | manual only | your files |
| \`@log\` | \`/var/log\` | no | logs survive rollbacks |
| \`@pkg\` | \`/var/cache/pacman/pkg\` | no | downloaded packages |
| \`@docker\` | \`/var/lib/docker\` | no | images, containers |
| \`@vm\` | \`$BTRFS_VM_DIR\` | no | copy-on-write off (VM disks) |
| \`@snapshots\` | \`/.snapshots\` (visible as \`/snapshots\`) | — | snapper's snapshots |

## Snapshots

- Every \`pacman\` run takes a *pre* and a *post* snapshot of \`/\` (snap-pac).
- The newest $SNAPPER_NUMBER_LIMIT are kept; older ones are deleted daily (snapper-cleanup.timer).
- Each snapshot appears in GRUB under **Arch Linux snapshots** (grub-btrfsd).
- \`/home\` is only snapshotted when you ask.

| Task | Command |
|---|---|
| See all snapshots | \`sudo snaptool list\` |
| What did snapshot pair 41/42 change | \`sudo snapper status 41..42\` |
| Manual snapshot of / | \`sudo snapper create -d "before X"\` |
| Roll the system back to N | boot it from GRUB (optional), then \`sudo snaptool rollback N\`, reboot |
| Remove the old system after a rollback | \`sudo snaptool clean\` |
| Snapshot /home | \`sudo snaptool home-snapshot\` |
| Get a file back from a /home snapshot | \`sudo snaptool home-open NAME\`, copy it out of \`/run/snaptool/open/NAME\`, \`sudo snaptool home-close NAME\` |
| Real disk usage | \`sudo btrfs filesystem usage /\` |

Which snapshot to roll back to: the **pre** one of the pacman run that broke
things. \`snaptool list\` (and the GRUB entries) show each snapshot's type
(\`pre\` = before the command, \`post\` = after it, \`single\` = manual), date
and the pacman command. Numbers alone don't tell: a manual snapshot shifts
the odd/even pattern.

Rolling back: if the system still works, run \`sudo snaptool rollback N\` from
it and reboot. If it doesn't boot, pick the pre snapshot under **Arch Linux
snapshots** in GRUB first (changes there are lost on reboot), run the same
command from inside it, then reboot into the normal entry. Afterwards
\`sudo snaptool clean\`.

**About snaptool:** it is not an Arch package. It is a small bash script from
dotfiles/archinstall (\`archinstall/snaptool\`), installed to
\`/usr/local/bin/snaptool\`, that only runs standard \`btrfs\`/\`snapper\`/\`mount\`
commands. The README ("What snaptool does underneath") has the same steps by
hand, e.g. for the Arch live ISO when this system won't boot at all.

Snapshots are on the same disk: they protect against mistakes, not against
the disk dying. Full explanation: README of dotfiles/archinstall, "btrfs".
EOF
    fi

    cat <<EOF

## Where things are

| What | Where |
|---|---|
| Kernel + initramfs | \`/boot/vmlinuz-linux\`, \`/boot/initramfs-linux.img\` |
| GRUB menu | \`/boot/grub/grub.cfg\` (regenerate: \`sudo grub-mkconfig -o /boot/grub/grub.cfg\`) |
EOF
    [[ -n "$efi_file" ]] && echo "| GRUB EFI file | \`$efi_file\` |"
    cat <<EOF
| Mounts | \`/etc/fstab\` |
| Initramfs hooks | \`/etc/mkinitcpio.conf\` (rebuild: \`sudo mkinitcpio -P\`) |
| Locale | \`/etc/locale.conf\`, timezone \`/etc/localtime\` |
| Console keymap | \`/etc/vconsole.conf\` |
| sudo rule | \`/etc/sudoers.d/99-wheel\` |
| Install choices (machine-readable) | \`/etc/archinstall-info\` |
EOF
    if [[ "$ROOT_FS" == "btrfs" ]]; then
      cat <<EOF
| snapper config | \`/etc/snapper/configs/root\` |
| snaptool | \`/usr/local/bin/snaptool\` (\`snaptool help\`) |
EOF
    fi

    cat <<EOF

## Enabled services

- \`NetworkManager\` — network
EOF
    [[ "$dm" != none ]] && echo "- \`$dm\` — login screen"
    case "$DETECTED_VIRT" in
      oracle)   echo "- \`vboxservice\` — VirtualBox guest integration" ;;
      kvm|qemu) echo "- \`qemu-guest-agent\` — QEMU guest integration" ;;
    esac
    if [[ "$ROOT_FS" == "btrfs" ]]; then
      cat <<EOF
- \`grub-btrfsd\` — adds new snapshots to the GRUB menu
- \`snapper-cleanup.timer\` — keeps the newest $SNAPPER_NUMBER_LIMIT snapshots
- \`btrfs-scrub@-.timer\` — monthly check of all data against its checksums
EOF
    fi
  } > "$f"
  chown "${USERNAME}:" "$f"
}

log "Writing install info, ~/system_summary.md and ~/system_check.sh"
write_install_info
write_summary
install -m 755 -o "$USERNAME" -g "$(id -gn "$USERNAME")" /root/system_check.sh "/home/${USERNAME}/system_check.sh"

log "Chroot setup finished"
