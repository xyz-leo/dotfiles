#!/usr/bin/env bash
# system_check.sh — verifies an install made by dotfiles/archinstall.
# Copied to the user's home at install time. Read-only: it changes nothing.
# Expected values come from /etc/archinstall-info (written by the installer).
#
#   ~/system_check.sh        (re-runs itself with sudo; some checks need root)

set -uo pipefail   # no -e: a failed check must not stop the others

if [[ $EUID -ne 0 ]]; then
  exec sudo "$0" "$@"
fi

INFO=/etc/archinstall-info
[[ -r "$INFO" ]] || { echo "Missing $INFO -- was this system installed by archinstall.sh?" >&2; exit 1; }
# shellcheck source=/dev/null
source "$INFO"

if [[ -t 1 ]]; then
  G=$'\e[32m' R=$'\e[31m' Y=$'\e[33m' B=$'\e[1m' N=$'\e[0m'
else
  G="" R="" Y="" B="" N=""
fi

PASS=0 FAIL=0 WARN=0
ok()      { echo "  ${G}✔${N} $*"; PASS=$((PASS + 1)); }
bad()     { echo "  ${R}✘${N} $*"; FAIL=$((FAIL + 1)); }
warn()    { echo "  ${Y}!${N} $*"; WARN=$((WARN + 1)); }
section() { echo; echo "${B}== $* ==${N}"; }

# check "<description>" <command...>  -> ✔ or ✘ depending on exit status
check() {
  local desc="$1"; shift
  if "$@" &>/dev/null; then ok "$desc"; else bad "$desc"; fi
}

enabled() { systemctl is-enabled --quiet "$1"; }
active()  { systemctl is-active  --quiet "$1"; }

service() {
  local unit="$1"
  if enabled "$unit"; then
    if active "$unit"; then ok "$unit enabled and running"
    else bad "$unit enabled but NOT running (journalctl -u $unit -b)"; fi
  else
    bad "$unit not enabled"
  fi
}

# ---------------------------------------------------------------------------
section "Install choices ($INFO)"
echo "  installed $INSTALL_DATE | fs=$ROOT_FS | boot=$BOOT_MODE | desktop=$DESKTOP_ENV | virt=$DETECTED_VIRT"

ROOT_TYPE=$(findmnt -no FSTYPE /)
if [[ "$ROOT_TYPE" == "overlay" ]]; then
  warn "/ is an overlay: you are booted into a SNAPSHOT from GRUB. Some checks below will differ."
fi

# ---------------------------------------------------------------------------
section "Boot"
if [[ "$BOOT_MODE" == "uefi" ]]; then
  check "booted in UEFI mode (/sys/firmware/efi exists)" test -d /sys/firmware/efi
  check "ESP mounted at $ESP_DIR (vfat)" bash -c "[[ \$(findmnt -no FSTYPE '$ESP_DIR') == vfat ]]"
  efi_file=$(find "$ESP_DIR/EFI" -iname '*.efi' 2>/dev/null | head -1)
  if [[ -n "$efi_file" ]]; then ok "GRUB's EFI file: $efi_file"; else bad "no .efi file under $ESP_DIR/EFI"; fi
else
  check "booted in BIOS mode (no /sys/firmware/efi)" test ! -d /sys/firmware/efi
fi
check "kernel at /boot/vmlinuz-linux" test -f /boot/vmlinuz-linux
check "initramfs at /boot/initramfs-linux.img" test -f /boot/initramfs-linux.img
check "GRUB menu at /boot/grub/grub.cfg" test -f /boot/grub/grub.cfg
if [[ "$ROOT_FS" == "btrfs" ]]; then
  boot_fs=$(findmnt -no FSTYPE --target /boot/vmlinuz-linux)
  if [[ "$boot_fs" == "btrfs" || "$boot_fs" == "overlay" ]]; then
    ok "kernel lives on btrfs (inside @, so it is part of every snapshot)"
  else
    bad "kernel lives on $boot_fs, expected btrfs"
  fi
fi

# ---------------------------------------------------------------------------
section "Disk"
if [[ "$ROOT_TYPE" == "$ROOT_FS" ]]; then ok "/ is $ROOT_FS"
elif [[ "$ROOT_TYPE" != "overlay" ]]; then bad "/ is $ROOT_TYPE, expected $ROOT_FS"; fi
swap=$(swapon --show=NAME,SIZE --noheadings | head -1)
if [[ -n "$swap" ]]; then ok "swap active: $swap"; else bad "no active swap"; fi
if [[ "$ROOT_FS" != "btrfs" ]]; then
  if [[ -n "${HOME_PART:-}" ]]; then
    check "/home is a separate partition ($HOME_PART)" bash -c "[[ \$(findmnt -no SOURCE /home) == '$HOME_PART' ]]"
  fi
fi

# ---------------------------------------------------------------------------
if [[ "$ROOT_FS" == "btrfs" ]]; then
  section "btrfs subvolumes"
  # subvolume:mountpoint -- same table as archinstall.sh
  for entry in "@:/" "@home:/home" "@log:/var/log" "@pkg:/var/cache/pacman/pkg" \
               "@docker:/var/lib/docker" "@snapshots:/.snapshots" "@vm:$BTRFS_VM_DIR"; do
    name="${entry%%:*}" dir="${entry#*:}"
    src=$(findmnt -no SOURCE --mountpoint "$dir" 2>/dev/null)
    if [[ "$src" == *"[/$name]" ]]; then
      ok "$(printf '%-11s -> %s' "$name" "$dir")"
    elif [[ "$name" == "@" && "$ROOT_TYPE" == "overlay" ]]; then
      warn "$(printf '%-11s -> %s' "$name" "$dir") (snapshot boot, / is an overlay)"
    else
      bad "$(printf '%-11s -> %s' "$name" "$dir") not mounted (found: ${src:-nothing})"
    fi
  done
  opts=$(findmnt -no OPTIONS /home)
  if [[ "$opts" == *compress=zstd* ]]; then ok "compression on (compress=zstd)"; else bad "compress=zstd missing from mount options"; fi
  if grep -q 'subvolid=' /etc/fstab; then bad "/etc/fstab still has subvolid= entries"; else ok "/etc/fstab mounts subvolumes by name (no subvolid=)"; fi
  if lsattr -d "$BTRFS_VM_DIR" 2>/dev/null | awk '{print $1}' | grep -q C; then
    ok "@vm has copy-on-write disabled (chattr +C)"
  else
    bad "@vm ($BTRFS_VM_DIR) is missing the C (no copy-on-write) attribute"
  fi
  check "@vm owned by $USERNAME" bash -c "[[ \$(stat -c %U '$BTRFS_VM_DIR') == '$USERNAME' ]]"

  section "Snapshots"
  check "/snapshots -> /.snapshots symlink" bash -c '[[ $(readlink /snapshots) == /.snapshots ]]'
  check "snapper config /etc/snapper/configs/root" test -f /etc/snapper/configs/root
  limit=$(sed -n 's/^NUMBER_LIMIT="\(.*\)"/\1/p' /etc/snapper/configs/root 2>/dev/null)
  timeline=$(sed -n 's/^TIMELINE_CREATE="\(.*\)"/\1/p' /etc/snapper/configs/root 2>/dev/null)
  if [[ "$limit" == "$SNAPPER_NUMBER_LIMIT" ]]; then ok "keeps the newest $limit snapshots"; else bad "NUMBER_LIMIT=$limit, expected $SNAPPER_NUMBER_LIMIT"; fi
  if [[ "$timeline" == "no" ]]; then ok "no hourly/daily snapshots (TIMELINE_CREATE=no)"; else bad "TIMELINE_CREATE=$timeline, expected no"; fi
  check "snap-pac installed (pre/post snapshot on every pacman run)" pacman -Q snap-pac
  check "snaptool at /usr/local/bin/snaptool" test -x /usr/local/bin/snaptool
  hooks=$(grep -E '^HOOKS=' /etc/mkinitcpio.conf)
  if [[ "$hooks" == *" udev "* && "$hooks" == *grub-btrfs-overlayfs* ]]; then
    ok "initramfs hooks: udev + grub-btrfs-overlayfs (snapshots bootable)"
  else
    bad "initramfs hooks unexpected: $hooks"
  fi
  check "GRUB menu has the snapshots placeholder" grep -q snapshots-btrfs /boot/grub/grub.cfg
  count=$(find /.snapshots -mindepth 1 -maxdepth 1 -name '[0-9]*' 2>/dev/null | wc -l)
  if (( count == 0 )); then
    warn "no snapshots yet -- run any pacman command (e.g. sudo pacman -S htop) to create the first pair"
  else
    ok "$count snapshot(s) in /.snapshots"
    check "GRUB snapshot menu generated (/boot/grub/grub-btrfs.cfg)" test -f /boot/grub/grub-btrfs.cfg
  fi
fi

# ---------------------------------------------------------------------------
section "Services"
service NetworkManager
case "$DESKTOP_ENV" in
  cinnamon) service lightdm ;;
  gnome)    service gdm ;;
  kde)      service sddm ;;
esac
case "$DETECTED_VIRT" in
  oracle)   service vboxservice ;;
  kvm|qemu) service qemu-guest-agent ;;
esac
if [[ "$ROOT_FS" == "btrfs" ]]; then
  service grub-btrfsd
  for t in snapper-cleanup.timer btrfs-scrub@-.timer; do
    if enabled "$t"; then ok "$t enabled"; else bad "$t not enabled"; fi
  done
fi

# ---------------------------------------------------------------------------
section "System identity"
check "hostname is $HOSTNAME (/etc/hostname)" bash -c "[[ \$(cat /etc/hostname) == '$HOSTNAME' ]]"
tz=$(readlink /etc/localtime); tz="${tz#*zoneinfo/}"
if [[ "$tz" == "$TIMEZONE" ]]; then ok "timezone $tz (/etc/localtime)"; else bad "timezone $tz, expected $TIMEZONE"; fi
check "LANG=$LOCALE_LANG (/etc/locale.conf)" grep -qx "LANG=$LOCALE_LANG" /etc/locale.conf
check "formats LC_TIME=$LOCALE_REGIONAL (/etc/locale.conf)" grep -qx "LC_TIME=$LOCALE_REGIONAL" /etc/locale.conf
check "locales generated ($LOCALE_LANG, $LOCALE_REGIONAL)" bash -c \
  "locale -a | grep -qix '${LOCALE_LANG/.UTF-8/.utf8}' && locale -a | grep -qix '${LOCALE_REGIONAL/.UTF-8/.utf8}'"
check "console keymap $KEYMAP_CONSOLE (/etc/vconsole.conf)" grep -qx "KEYMAP=$KEYMAP_CONSOLE" /etc/vconsole.conf

section "User"
check "user $USERNAME exists" id "$USERNAME"
check "$USERNAME is in wheel (sudo)" bash -c "id -nG '$USERNAME' | tr ' ' '\n' | grep -qx wheel"
check "sudo rule /etc/sudoers.d/99-wheel valid" visudo -cf /etc/sudoers.d/99-wheel

# ---------------------------------------------------------------------------
echo
echo "${B}Result:${N} ${G}$PASS passed${N}, ${R}$FAIL failed${N}, ${Y}$WARN warnings${N}"
(( FAIL == 0 ))
