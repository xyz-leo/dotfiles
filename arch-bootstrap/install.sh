#!/usr/bin/env bash
# Stage 1 — run this from the Arch ISO live environment (as root).
# Partitions the disk, formats it, pacstraps the base system, and
# hands off to chroot-setup.sh for in-chroot configuration.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/config.sh"

log()  { echo -e "\n==> $*"; }
err()  { echo "ERROR: $*" >&2; }

# btrfs layout: "subvolume:mountpoint", mounted in this order (@ must be
# first, it becomes /). Everything except @ is kept OUT of snapper's
# snapshots of /, so rolling the system back never touches your files,
# logs, package cache, containers or VMs. @vm is created here too but is
# mounted by chroot-setup.sh, since it lives under the user's home, which
# doesn't exist until the user is created.
BTRFS_SUBVOLS=(
  "@:/"
  "@home:/home"
  "@log:/var/log"
  "@pkg:/var/cache/pacman/pkg"
  "@docker:/var/lib/docker"
  "@snapshots:/.snapshots"
)

check_root() {
  [[ $EUID -eq 0 ]] || { err "Must run as root."; exit 1; }
}

check_internet() {
  ping -c1 -W2 archlinux.org &>/dev/null || { err "No internet connection."; exit 1; }
}

part_suffix() {
  local disk="$1" num="$2"
  if [[ "$disk" =~ [0-9]$ ]]; then
    echo "${disk}p${num}"
  else
    echo "${disk}${num}"
  fi
}

detect_disk() {
  [[ -n "$DISK" ]] && return

  mapfile -t disks < <(lsblk -dnpo NAME,TYPE | awk '$2=="disk"{print $1}')
  if [[ ${#disks[@]} -eq 0 ]]; then
    err "No disks found."
    exit 1
  elif [[ ${#disks[@]} -eq 1 ]]; then
    DISK="${disks[0]}"
  else
    echo "Multiple disks found:"
    lsblk -dpo NAME,SIZE,MODEL
    local i=1
    for d in "${disks[@]}"; do
      echo "  $i) $d"
      ((i++))
    done
    read -rp "Select disk number: " choice
    DISK="${disks[$((choice - 1))]}"
  fi
}

swap_size_mib() {
  local ram_mib
  ram_mib=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
  if (( ram_mib <= 2048 )); then
    echo $(( ram_mib * 2 ))
  elif (( ram_mib <= 8192 )); then
    echo "$ram_mib"
  else
    echo 8192
  fi
}

detect_microcode() {
  local vendor
  vendor=$(awk -F: '/vendor_id/{print $2; exit}' /proc/cpuinfo | tr -d ' ')
  case "$vendor" in
    GenuineIntel) echo "intel-ucode" ;;
    AuthenticAMD) echo "amd-ucode" ;;
    *) echo "" ;;
  esac
}

detect_virt() {
  # systemd-detect-virt prints "none" on bare metal too, but still exits
  # non-zero in that case (its exit code is a separate is-virtualized
  # boolean) -- naively `|| echo "none"` on that double-prints ("none\nnone").
  local out
  out=$(systemd-detect-virt 2>/dev/null) || true
  echo "${out:-none}"
}

# Boot mode is an explicit user choice, not auto-detected -- virtualization
# detection (systemd-detect-virt) turned out to be an unreliable signal for
# this (e.g. reports "none" oddly on some bare-metal boards), so it's no
# longer used to pick BIOS vs UEFI. DETECTED_VIRT is still used separately
# for guest-utils package/service selection.
prompt_boot_mode() {
  if [[ "$AUTO_CONFIRM" == true ]]; then
    BOOT_MODE="uefi"
    return
  fi

  echo
  echo "Boot mode:"
  echo "  0) BIOS (legacy, MBR, no ESP)"
  echo "  1) UEFI (GPT + ESP)"
  read -rp "Choice [0/1] (default: 1): " choice
  choice="${choice:-1}"

  case "$choice" in
    0) BOOT_MODE="bios" ;;
    1) BOOT_MODE="uefi" ;;
    *) err "Invalid choice '$choice'."; exit 1 ;;
  esac

  if [[ "$BOOT_MODE" == "uefi" && ! -d /sys/firmware/efi/efivars ]]; then
    log "Warning: this session doesn't look like it's booted in UEFI mode (/sys/firmware/efi/efivars missing) -- grub-install may fail later."
  fi
}

prompt_filesystem() {
  if [[ "$AUTO_CONFIRM" != true ]]; then
    local default=0
    [[ "$ROOT_FS" == "btrfs" ]] && default=1

    echo
    echo "Root filesystem:"
    echo "  0) ext4"
    echo "  1) btrfs (subvolumes + snapper snapshots, bootable from GRUB)"
    read -rp "Choice [0/1] (default: $default): " choice
    choice="${choice:-$default}"

    case "$choice" in
      0) ROOT_FS="ext4" ;;
      1) ROOT_FS="btrfs" ;;
      *) err "Invalid choice '$choice'."; exit 1 ;;
    esac
  fi

  case "$ROOT_FS" in
    ext4|btrfs) ;;
    *) err "Unsupported ROOT_FS: $ROOT_FS (use ext4 or btrfs)"; exit 1 ;;
  esac

  # On btrfs the ESP is mounted at /efi instead of /boot, so /boot (kernel +
  # initramfs) lives inside the @ subvolume and is captured by every
  # snapshot -- a rollback then always gets a kernel matching its modules.
  if [[ "$ROOT_FS" == "btrfs" ]]; then
    ESP_DIR="/efi"
  else
    ESP_DIR="/boot"
  fi
}

prompt_locale() {
  [[ "$AUTO_CONFIRM" == true ]] && return

  echo
  echo "Locale / timezone:"
  echo "  0) $LOCALE_LANG, $TIMEZONE"
  echo "  1) $ALT_LOCALE_LANG, $ALT_TIMEZONE"
  echo "  2) $LOCALE_LANG system language, $ALT_LOCALE_REGIONAL formats (date, money, units), $ALT_TIMEZONE"
  read -rp "Choice [0-2] (default: 0): " choice
  choice="${choice:-0}"

  case "$choice" in
    0) ;;
    1)
      LOCALE_LANG="$ALT_LOCALE_LANG"
      LOCALE_REGIONAL="$ALT_LOCALE_REGIONAL"
      TIMEZONE="$ALT_TIMEZONE"
      ;;
    2)
      # LANG (messages, menus) stays as is; only the LC_* categories that
      # chroot-setup.sh fills from LOCALE_REGIONAL switch to the preset.
      LOCALE_REGIONAL="$ALT_LOCALE_REGIONAL"
      TIMEZONE="$ALT_TIMEZONE"
      ;;
    *) err "Invalid choice '$choice'."; exit 1 ;;
  esac
}

prompt_separate_home() {
  # btrfs: /home is the @home subvolume, which shares the free space with
  # everything else -- a separate partition would only take that away.
  if [[ "$ROOT_FS" == "btrfs" ]]; then
    SEPARATE_HOME=false
    return
  fi
  [[ "$AUTO_CONFIRM" == true ]] && return

  read -rp "Create a separate /home partition? [y/N]: " ans
  if [[ "$ans" =~ ^[Yy] ]]; then
    SEPARATE_HOME=true
    read -rp "Root partition size in GiB (default: $(( ROOT_SIZE_MIB / 1024 ))): " gib
    if [[ -n "$gib" ]]; then
      ROOT_SIZE_MIB=$(( gib * 1024 ))
    fi
  else
    SEPARATE_HOME=false
  fi
}

virt_packages_for() {
  case "$1" in
    oracle)    echo "virtualbox-guest-utils" ;;
    kvm|qemu)  echo "qemu-guest-agent" ;;
    *)         echo "" ;;
  esac
}

de_packages_for() {
  case "$DESKTOP_ENV" in
    cinnamon)
      echo "xorg-server xorg-xinit lightdm lightdm-gtk-greeter cinnamon gnome-terminal gvfs gvfs-smb network-manager-applet xdg-user-dirs"
      ;;
    gnome)
      # "gnome" group already pulls in gdm and the full core app set (files,
      # terminal, settings, etc); "gnome-extra" adds the rest (archive
      # manager, tweaks, boxes, ...) for a fuller install.
      echo "gnome gnome-extra"
      ;;
    kde)
      # "plasma" is the desktop shell; "kde-applications" is the full KDE
      # app suite. Neither pulls in sddm itself (only its config module),
      # so it's listed separately.
      echo "plasma kde-applications sddm"
      ;;
    none) echo "" ;;
    *) err "Unknown DESKTOP_ENV: $DESKTOP_ENV"; exit 1 ;;
  esac
}

prompt_install_type() {
  [[ "$AUTO_CONFIRM" == true ]] && return

  local default
  case "$DESKTOP_ENV" in
    none)     default=0 ;;
    gnome)    default=2 ;;
    kde)      default=3 ;;
    *)        default=1 ;;  # cinnamon, or any unrecognized value in config.sh
  esac

  echo
  echo "Install type:"
  echo "  0) Minimal (no desktop environment)"
  echo "  1) Cinnamon"
  echo "  2) GNOME (full)"
  echo "  3) KDE Plasma (full)"
  read -rp "Choice [0-3] (default: $default): " choice
  choice="${choice:-$default}"

  case "$choice" in
    0) DESKTOP_ENV="none" ;;
    1) DESKTOP_ENV="cinnamon" ;;
    2) DESKTOP_ENV="gnome" ;;
    3) DESKTOP_ENV="kde" ;;
    *) err "Invalid choice '$choice'."; exit 1 ;;
  esac
}

prompt_update_keyring() {
  UPDATE_KEYRING=false
  [[ "$AUTO_CONFIRM" == true ]] && return

  read -rp "Update keyrings before installing packages? Only needed if pacstrap fails on an old ISO. [y/N]: " ans
  [[ "$ans" =~ ^[Yy] ]] && UPDATE_KEYRING=true
  return 0
}

update_keyring() {
  log "Updating archlinux-keyring"
  pacman -Sy --noconfirm archlinux-keyring
}

confirm_plan() {
  echo
  echo "About to install Arch Linux with the following plan:"
  echo "  Disk:       $DISK (ALL DATA WILL BE ERASED)"
  echo "  Boot mode:  $BOOT_MODE"
  if [[ "$BOOT_MODE" == "uefi" ]]; then
    echo "  EFI:        ${EFI_SIZE_MIB}MiB, mounted at $ESP_DIR"
  fi
  echo "  Swap mode:  $SWAP_MODE"
  echo "  Root fs:    $ROOT_FS"
  if [[ "$ROOT_FS" == "btrfs" ]]; then
    local entry
    echo "  Subvolumes: (mount options: $BTRFS_MOUNT_OPTS)"
    for entry in "${BTRFS_SUBVOLS[@]}"; do
      printf '              %-11s -> %s\n' "${entry%%:*}" "${entry#*:}"
    done
    printf '              %-11s -> %s (no copy-on-write)\n' "@vm" "$BTRFS_VM_DIR"
    echo "  Snapshots:  snapper + snap-pac (keep $SNAPPER_NUMBER_LIMIT), grub-btrfs menu"
  fi
  if [[ "$SEPARATE_HOME" == true ]]; then
    echo "  Root size:  ${ROOT_SIZE_MIB}MiB, /home gets the rest"
  elif [[ "$ROOT_FS" == "btrfs" ]]; then
    echo "  Home:       @home subvolume (shares space with /)"
  else
    echo "  Home:       none (/home lives on root)"
  fi
  echo "  Hostname:   $HOSTNAME"
  echo "  User:       $USERNAME ($USER_GROUPS)"
  echo "  Locale:     $LOCALE_LANG (regional: $LOCALE_REGIONAL)"
  echo "  Timezone:   $TIMEZONE"
  echo "  Keymap:     $KEYMAP_CONSOLE (X11: $KEYMAP_X11_LAYOUT/$KEYMAP_X11_MODEL)"
  echo "  Desktop:    $DESKTOP_ENV"
  echo "  Keyring:    $([[ "$UPDATE_KEYRING" == true ]] && echo "update before install" || echo "skip")"
  echo "  Virt:       $DETECTED_VIRT"
  echo

  [[ "$AUTO_CONFIRM" == true ]] && return

  read -rp "Type 'yes' to continue: " ans
  [[ "$ans" == "yes" ]] || { echo "Aborted."; exit 1; }
}

deactivate_disk() {
  # A previous failed run may have left a mount and/or active swap on this
  # disk (format_partitions runs swapon before mount_partitions runs, so a
  # failure in between leaves swap on) -- both make the disk "busy" and
  # block wipefs/parted below with no useful error message otherwise.
  umount -R /mnt 2>/dev/null || true
  local dev
  while read -r dev; do
    [[ "$dev" == "$DISK"* ]] && swapoff "$dev" 2>/dev/null || true
  done < <(swapon --show=NAME --noheadings 2>/dev/null)
  return 0
}

partition_disk() {
  log "Partitioning $DISK"

  deactivate_disk

  # Wipe any filesystem/partition-table signatures left over from a previous
  # install on this disk (common when re-testing in a VM) -- otherwise stale
  # superblocks at offsets that land inside the new partitions can confuse
  # blkid/mount later, especially when switching between GPT and MBR.
  wipefs -a "$DISK"

  local swap_mib
  if [[ "$SWAP_MODE" == "auto" ]]; then
    swap_mib=$(swap_size_mib)
  else
    swap_mib="$SWAP_SIZE_MIB"
  fi

  HOME_PART=""

  if [[ "$BOOT_MODE" == "uefi" ]]; then
    local efi_end=$(( 1 + EFI_SIZE_MIB ))
    local swap_end=$(( efi_end + swap_mib ))

    if [[ "$SEPARATE_HOME" == true ]]; then
      local root_end=$(( swap_end + ROOT_SIZE_MIB ))

      parted --script "$DISK" \
        mklabel gpt \
        mkpart ESP fat32 1MiB "${efi_end}MiB" \
        set 1 esp on \
        mkpart primary linux-swap "${efi_end}MiB" "${swap_end}MiB" \
        mkpart primary "$ROOT_FS" "${swap_end}MiB" "${root_end}MiB" \
        mkpart primary "$ROOT_FS" "${root_end}MiB" 100%

      partprobe "$DISK"
      udevadm settle

      EFI_PART=$(part_suffix "$DISK" 1)
      SWAP_PART=$(part_suffix "$DISK" 2)
      ROOT_PART=$(part_suffix "$DISK" 3)
      HOME_PART=$(part_suffix "$DISK" 4)
    else
      parted --script "$DISK" \
        mklabel gpt \
        mkpart ESP fat32 1MiB "${efi_end}MiB" \
        set 1 esp on \
        mkpart primary linux-swap "${efi_end}MiB" "${swap_end}MiB" \
        mkpart primary "$ROOT_FS" "${swap_end}MiB" 100%

      partprobe "$DISK"
      udevadm settle

      EFI_PART=$(part_suffix "$DISK" 1)
      SWAP_PART=$(part_suffix "$DISK" 2)
      ROOT_PART=$(part_suffix "$DISK" 3)
    fi
  else
    # No ESP needed for legacy BIOS: GRUB embeds itself in the MBR gap and
    # /boot just lives inside the root filesystem.
    local swap_end=$(( 1 + swap_mib ))

    if [[ "$SEPARATE_HOME" == true ]]; then
      local root_end=$(( swap_end + ROOT_SIZE_MIB ))

      parted --script "$DISK" \
        mklabel msdos \
        mkpart primary linux-swap 1MiB "${swap_end}MiB" \
        mkpart primary "$ROOT_FS" "${swap_end}MiB" "${root_end}MiB" \
        set 2 boot on \
        mkpart primary "$ROOT_FS" "${root_end}MiB" 100%

      partprobe "$DISK"
      udevadm settle

      SWAP_PART=$(part_suffix "$DISK" 1)
      ROOT_PART=$(part_suffix "$DISK" 2)
      HOME_PART=$(part_suffix "$DISK" 3)
    else
      parted --script "$DISK" \
        mklabel msdos \
        mkpart primary linux-swap 1MiB "${swap_end}MiB" \
        mkpart primary "$ROOT_FS" "${swap_end}MiB" 100% \
        set 2 boot on

      partprobe "$DISK"
      udevadm settle

      SWAP_PART=$(part_suffix "$DISK" 1)
      ROOT_PART=$(part_suffix "$DISK" 2)
    fi
  fi
}

format_partitions() {
  log "Formatting partitions"
  [[ "$BOOT_MODE" == "uefi" ]] && mkfs.fat -F32 "$EFI_PART"
  mkswap "$SWAP_PART"
  swapon "$SWAP_PART"
  if [[ "$ROOT_FS" == "btrfs" ]]; then
    mkfs.btrfs -f "$ROOT_PART"   # btrfs forces with lowercase -f
  else
    "mkfs.${ROOT_FS}" -F "$ROOT_PART"
  fi
  if [[ -n "$HOME_PART" ]]; then
    "mkfs.${ROOT_FS}" -F "$HOME_PART"
  fi
}

create_btrfs_subvolumes() {
  log "Creating btrfs subvolumes"
  # Mount the top level of the filesystem (no subvol= option) just long
  # enough to create the subvolumes as its direct children.
  mount "$ROOT_PART" /mnt
  local entry
  for entry in "${BTRFS_SUBVOLS[@]}"; do
    btrfs subvolume create "/mnt/${entry%%:*}"
  done
  btrfs subvolume create /mnt/@vm
  # +C = no copy-on-write. Set on the empty subvolume so every VM disk image
  # created inside inherits it (CoW on big, randomly-written image files
  # fragments them badly). Costs checksums/compression for those files only.
  chattr +C /mnt/@vm
  umount /mnt
}

mount_partitions() {
  log "Mounting partitions"
  if [[ "$ROOT_FS" == "btrfs" ]]; then
    local entry name dir
    for entry in "${BTRFS_SUBVOLS[@]}"; do
      name="${entry%%:*}"
      dir="${entry#*:}"
      mount --mkdir -o "${BTRFS_MOUNT_OPTS},subvol=/${name}" "$ROOT_PART" "/mnt${dir%/}"
    done
  else
    mount "$ROOT_PART" /mnt
  fi
  if [[ "$BOOT_MODE" == "uefi" ]]; then
    mount --mkdir "$EFI_PART" "/mnt${ESP_DIR}"
  fi
  if [[ -n "$HOME_PART" ]]; then
    mount --mkdir "$HOME_PART" /mnt/home
  fi
}

pacstrap_system() {
  log "Installing base system (pacstrap)"

  local microcode virt_pkgs de_pkgs
  microcode=$(detect_microcode)
  virt_pkgs=$(virt_packages_for "$DETECTED_VIRT")
  de_pkgs=$(de_packages_for)

  local pkgs=(base linux linux-firmware networkmanager grub sudo vim nano git base-devel)
  [[ "$BOOT_MODE" == "uefi" ]] && pkgs+=(efibootmgr)
  # inotify-tools: needed by grub-btrfsd to watch for new snapshots.
  [[ "$ROOT_FS" == "btrfs" ]] && pkgs+=(btrfs-progs snapper snap-pac grub-btrfs inotify-tools)
  [[ -n "$microcode" ]] && pkgs+=("$microcode")
  [[ -n "$virt_pkgs" ]] && pkgs+=($virt_pkgs)
  [[ -n "$de_pkgs" ]] && pkgs+=($de_pkgs)

  pacstrap -K /mnt "${pkgs[@]}"
}

genfstab_system() {
  log "Generating fstab"
  genfstab -U /mnt >> /mnt/etc/fstab
  if [[ "$ROOT_FS" == "btrfs" ]]; then
    # genfstab writes both subvolid=N and subvol=/@name. The id changes when
    # a snapshot is restored as the new @, so mounting by id would keep
    # booting the old one -- keep only the name.
    sed -i -E 's/,subvolid=[0-9]+//; s/subvolid=[0-9]+,//' /mnt/etc/fstab
  fi
}

prompt_passwords() {
  local pw1 pw2

  read -rsp "Root password: " pw1; echo
  read -rsp "Confirm root password: " pw2; echo
  [[ "$pw1" == "$pw2" ]] || { err "Passwords do not match."; exit 1; }
  ROOT_PASSWORD="$pw1"

  read -rsp "Password for user $USERNAME: " pw1; echo
  read -rsp "Confirm password for $USERNAME: " pw2; echo
  [[ "$pw1" == "$pw2" ]] || { err "Passwords do not match."; exit 1; }
  USER_PASSWORD="$pw1"
}

prepare_chroot() {
  log "Preparing chroot setup"
  cp "$SCRIPT_DIR/config.sh" /mnt/root/config.sh
  cp "$SCRIPT_DIR/chroot-setup.sh" /mnt/root/chroot-setup.sh
  cp "$SCRIPT_DIR/system_check.sh" /mnt/root/system_check.sh
  chmod +x /mnt/root/chroot-setup.sh
  # Snapshot/rollback helper for the btrfs layout (see README, "btrfs").
  if [[ "$ROOT_FS" == "btrfs" ]]; then
    install -Dm755 "$SCRIPT_DIR/snaptool" /mnt/usr/local/bin/snaptool
  fi

  install -m 600 /dev/null /mnt/root/.arch-bootstrap_secrets
  cat > /mnt/root/.arch-bootstrap_secrets <<EOF
ROOT_PASSWORD='${ROOT_PASSWORD}'
USER_PASSWORD='${USER_PASSWORD}'
DETECTED_VIRT='${DETECTED_VIRT}'
BOOT_MODE='${BOOT_MODE}'
DISK='${DISK}'
DESKTOP_ENV='${DESKTOP_ENV}'
ROOT_FS='${ROOT_FS}'
ROOT_PART='${ROOT_PART}'
ESP_DIR='${ESP_DIR}'
EFI_PART='${EFI_PART:-}'
SWAP_PART='${SWAP_PART}'
HOME_PART='${HOME_PART:-}'
LOCALE_LANG='${LOCALE_LANG}'
LOCALE_REGIONAL='${LOCALE_REGIONAL}'
TIMEZONE='${TIMEZONE}'
EOF
}

run_chroot() {
  log "Entering chroot for system configuration"
  arch-chroot /mnt /root/chroot-setup.sh
}

cleanup_chroot_files() {
  rm -f /mnt/root/.arch-bootstrap_secrets /mnt/root/config.sh /mnt/root/chroot-setup.sh /mnt/root/system_check.sh
}

main() {
  check_root
  check_internet

  prompt_install_type
  prompt_locale
  prompt_boot_mode
  prompt_filesystem
  prompt_separate_home

  detect_disk
  DETECTED_VIRT=$(detect_virt)

  prompt_passwords
  prompt_update_keyring
  confirm_plan

  partition_disk
  format_partitions
  [[ "$ROOT_FS" == "btrfs" ]] && create_btrfs_subvolumes
  mount_partitions
  [[ "$UPDATE_KEYRING" == true ]] && update_keyring
  pacstrap_system
  genfstab_system

  prepare_chroot
  trap cleanup_chroot_files EXIT
  run_chroot

  log "Installation finished. Unmounting."
  umount -R /mnt
  swapoff "$SWAP_PART" || true

  echo
  echo "All done. Run 'reboot' when ready."
  echo "After logging in: read ~/system_summary.md and run ~/system_check.sh"
}

main "$@"
