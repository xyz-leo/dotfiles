#!/usr/bin/env bash
# Configuration for archinstall.sh — edit before running.
# Leave DISK empty to auto-detect (only safe when the machine has a single disk).

# --- Disk / partitioning ---
DISK=""                 # e.g. "/dev/sda" or "/dev/nvme0n1"; empty = auto-detect / prompt
EFI_SIZE_MIB=1024        # fixed EFI partition size, in MiB

# ROOT_FS: "ext4" or "btrfs". Default answer for the "Root filesystem" prompt;
# used as-is when AUTO_CONFIRM is true. btrfs ignores SEPARATE_HOME (/home is
# the @home subvolume instead) -- see the btrfs section below.
ROOT_FS="ext4"

# SWAP_MODE:
#   auto  -> size derived from RAM (see swap_size_mib() in archinstall.sh)
#   fixed -> use SWAP_SIZE_MIB below
SWAP_MODE="auto"
SWAP_SIZE_MIB=10240

# SEPARATE_HOME=true carves out a dedicated /home partition: root gets a
# fixed size (ROOT_SIZE_MIB) and /home takes all remaining space. false
# keeps a single root partition using all remaining space (current
# behavior). Overridden at runtime by the "separate /home?" prompt unless
# AUTO_CONFIRM is true, in which case this value is used as-is.
SEPARATE_HOME=false
ROOT_SIZE_MIB=61440      # 60GiB; only used when SEPARATE_HOME=true

# --- System identity ---
HOSTNAME="arch"
USERNAME="admin"
USER_GROUPS="wheel,video,audio,storage"

# --- btrfs (only used when ROOT_FS=btrfs) ---
# Mount options for every subvolume. noatime: don't write on every file read.
# compress=zstd: transparent compression (zstd level 3 by default).
BTRFS_MOUNT_OPTS="noatime,compress=zstd"
# How many snapper snapshots of / to keep. snap-pac takes 2 per pacman run
# (pre + post), so 10 covers roughly the last 5 pacman runs.
SNAPPER_NUMBER_LIMIT=10
# Where the @vm subvolume (copy-on-write disabled, for VM disk images) is
# mounted. Default = VirtualBox's default VM folder for USERNAME.
BTRFS_VM_DIR="/home/${USERNAME}/VirtualBox VMs"

# --- Locale / keyboard / timezone ---
LOCALE_LANG="en_US.UTF-8"
LOCALE_REGIONAL="en_US.UTF-8"   # used for LC_TIME, LC_MONETARY, LC_PAPER, LC_MEASUREMENT, LC_NAME, LC_ADDRESS, LC_TELEPHONE
TIMEZONE="UTC"

# Alternative preset offered by the "Locale / timezone" prompt.
#   0 -> LOCALE_*/TIMEZONE above (default)
#   1 -> ALT_* below for everything
#   2 -> LOCALE_LANG above as system language, ALT_LOCALE_REGIONAL for
#        formats (date, money, units...), ALT_TIMEZONE
# Keymaps are not affected.
ALT_LOCALE_LANG="pt_BR.UTF-8"
ALT_LOCALE_REGIONAL="pt_BR.UTF-8"
ALT_TIMEZONE="America/Sao_Paulo"

KEYMAP_CONSOLE="us"
KEYMAP_X11_LAYOUT="us"
KEYMAP_X11_MODEL="pc105"

# --- Desktop environment ---
# Supported: "cinnamon", "gnome", "kde", "none"
# Overridden at runtime by the "minimal or desktop environment" prompt unless
# AUTO_CONFIRM is true, in which case this value is used as-is.
DESKTOP_ENV="cinnamon"

# --- Behavior ---
# AUTO_CONFIRM=true skips ALL interactive prompts (install type, keyring
# update, and the destructive-action confirmation) and runs fully on the
# values in this file — DESKTOP_ENV above is used untouched, and the keyring
# is not refreshed. Use with care.
AUTO_CONFIRM=false
