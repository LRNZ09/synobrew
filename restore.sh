#!/usr/bin/env bash
# restore.sh — idempotently (re)create synobrew's DSM shims + prefix bind mount.
# Run by install.sh (as root, via sudo) to set up the mount + ldd/os-release
# shims. The DSM boot task does NOT run this script: reboot persistence is a
# self-contained inline `mount` command in the Task Scheduler entry (root-only
# config), so no user-owned file is executed as root at boot. Config comes from
# the SB_* env install.sh passes through sudo. The store and the owner have no
# default: with those of root, an empty store would hide a working Homebrew.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib/common.sh"

SB_PREFIX_MOUNT="${SB_PREFIX_MOUNT:-/home/linuxbrew}"
SB_PREFIX_STORE="${SB_PREFIX_STORE:?not set. Run install.sh, which passes it}"
SB_OWNER="${SB_OWNER:?not set. Run install.sh, which passes it}"
SB_LDD="${SB_LDD:-/usr/bin/ldd}"
SB_OSRELEASE="${SB_OSRELEASE:-/etc/os-release}"
SB_LIBC="${SB_LIBC:-/usr/lib/libc.so.6}"
SB_DSM_VERSION_FILE="${SB_DSM_VERSION_FILE:-/etc.defaults/VERSION}"
SB_MOUNT="${SB_MOUNT:-mount}"

log() { printf 'synobrew(restore): %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
run() { if $DRY_RUN; then printf '[dry-run] %s\n' "$*" >&2; else "$@"; fi; }

DRY_RUN=false
for arg in "$@"; do
  case "$arg" in --dry-run) DRY_RUN=true ;; *) die "unknown argument: $arg" ;; esac
done

ensure_mount() {
  run mkdir -p "$SB_PREFIX_MOUNT" "$SB_PREFIX_STORE"
  # Skip if the store is already bind-mounted at the prefix. Detect via dev:inode
  # equality (a bind mount makes the two paths the same directory), NOT `mountpoint`,
  # which is unreliable/absent on DSM's busybox userland and can't see bind mounts
  # there — so a re-run would otherwise stack a duplicate mount every time.
  local mount_di store_di
  mount_di="$(sb_dev_inode "$SB_PREFIX_MOUNT")"
  store_di="$(sb_dev_inode "$SB_PREFIX_STORE")"
  if [ -n "$mount_di" ] && [ "$mount_di" = "$store_di" ]; then
    log "already mounted: $SB_PREFIX_MOUNT"
  else
    run "$SB_MOUNT" -o bind "$SB_PREFIX_STORE" "$SB_PREFIX_MOUNT"
    $DRY_RUN || log "bind-mounted $SB_PREFIX_STORE -> $SB_PREFIX_MOUNT"
  fi
  run chown "$SB_OWNER" "$SB_PREFIX_MOUNT"
  # The store must be user-owned too — brew owns its prefix.
  run chown "$SB_OWNER" "$SB_PREFIX_STORE"
}

# The words "system file", "shim", "original" and "backup" are defined in GLOSSARY.md.
is_shim() { grep -qs '^# synobrew .* shim' "$1"; }

write_shim() {
  # $1 system file, $2 mode, the content on stdin. The rename replaces a symlink and does not
  # write to its target, and a write that fails leaves the old file complete.
  local new; new="$(cat)"
  if is_shim "$1"; then
    if [ "$(cat "$1")" = "$new" ]; then
      run chmod "$2" "$1"; log "shim is up to date: $1"; return
    fi
  elif [ -e "$1" ] || [ -L "$1" ]; then
    local bak; bak="$(sb_bak_name "$1" "$(date +%s)")"
    # A part of a copy must not stay: it looks like a backup, and somebody can move it back.
    run cp -a "$1" "$bak" || { rm -f "$bak"; die "cannot back up $1 (not changed)."; }
    $DRY_RUN || log "backed up $1 -> $bak"
  fi
  if $DRY_RUN; then printf '[dry-run] write shim -> %s\n' "$1" >&2; return; fi
  local tmp="$1.synobrew.tmp.$$"
  if ! { printf '%s\n' "$new" > "$tmp" && chmod "$2" "$tmp" && mv -f "$tmp" "$1"; }; then
    rm -f "$tmp"; die "cannot write $1 (not changed)."
  fi
  log "wrote shim: $1"
}

ensure_ldd() {
  # An original that prints a version is all that Homebrew needs. No pipe here: grep -q
  # closes it at the first match, and with pipefail the check then fails.
  if ! is_shim "$SB_LDD" && [[ "$("$SB_LDD" --version 2>/dev/null)" =~ [0-9]+\.[0-9]+ ]]; then
    log "keeping the original ldd: $SB_LDD"; return
  fi
  write_shim "$SB_LDD" 755 <<EOF
#!/bin/sh
# synobrew ldd shim — Homebrew probes 'ldd --version' for glibc; DSM has no ldd.
v=\$(${SB_LIBC} 2>/dev/null | sed -n 's/.*version \\([0-9][0-9]*\\.[0-9][0-9]*\\).*/\\1/p' | head -n1)
[ -n "\$v" ] || v=2.20
echo "ldd (synobrew shim) \$v"
EOF
}

ensure_osrelease() {
  local pv
  # shellcheck source=/dev/null
  pv="$( . "$SB_DSM_VERSION_FILE" 2>/dev/null; echo "${productversion:-7}" )"
  write_shim "$SB_OSRELEASE" 644 <<EOF
# synobrew os-release shim
NAME="Synology DSM"
ID=synology
ID_LIKE=linux
PRETTY_NAME="Synology DSM ${pv}"
VERSION="${pv}"
VERSION_ID="${pv}"
EOF
}

main() {
  ensure_mount
  ensure_ldd
  ensure_osrelease
  $DRY_RUN || log "restore complete"
}
main
