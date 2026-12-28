#!/usr/bin/env bash
# install.sh — install-or-repair Homebrew on Synology DSM 7.x. Run over SSH as a
# non-root admin user. Auditable by design; see README.md.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib/common.sh"

DRY_RUN=false
ASSUME_YES=false

# --- injectable paths / commands (production defaults) ---
SB_HOME="${SB_HOME:-$HOME}"
SB_PREFIX_MOUNT="${SB_PREFIX_MOUNT:-/home/linuxbrew}"
SB_PREFIX_STORE="${SB_PREFIX_STORE:-$SB_HOME/.tools/synobrew/prefix}"
SB_LDD="${SB_LDD:-/usr/bin/ldd}"
SB_OSRELEASE="${SB_OSRELEASE:-/etc/os-release}"
SB_DSM_VERSION_FILE="${SB_DSM_VERSION_FILE:-/etc.defaults/VERSION}"
SB_LIBC="${SB_LIBC:-/usr/lib/libc.so.6}"
SB_HOMES_DIR="${SB_HOMES_DIR:-/var/services/homes}"
SB_MOUNT="${SB_MOUNT:-mount}"
SB_PROC_MOUNTS="${SB_PROC_MOUNTS:-/proc/mounts}"   # injectable; migrate reads it to detect a foreign mount at the prefix (DSM has no `mountpoint`)
SB_PROC="${SB_PROC:-/proc}"                      # injectable; migrate looks there for programs that use the old prefix
SB_PGREP="${SB_PGREP:-pgrep}"                  # injectable; guarded (may be absent on DSM's base userland)
SB_SUDO="${SB_SUDO:-sudo}"
SB_UNAME_M="${SB_UNAME_M:-$(uname -m)}"
SB_GIT="${SB_GIT:-git}"
# Command name of the parent process (the interactive shell that launched us). On
# DSM $SHELL is the passwd login shell (often /bin/sh) even when the user runs
# fish, so persist_shellenv also consults this to target the right rc file. Reads
# /proc first (reliable on DSM's busybox userland), falls back to ps; injectable.
SB_PARENT_COMM="${SB_PARENT_COMM:-$( { cat "/proc/${PPID:-0}/comm" 2>/dev/null || ps -o comm= -p "${PPID:-0}" 2>/dev/null; } | tr -d '[:space:]' || true)}"
SB_BREW_INSTALL_URL="${SB_BREW_INSTALL_URL:-https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh}"
SB_EUID="${SB_EUID:-$(id -u)}"
# Forward-declared for Tasks 6/7; tests point these at stubs. The ${X:-...}
# self-default counts as a read, so shellcheck does not flag SC2034.
SB_BREW="${SB_BREW:-brew}"                 # foreign-prefix probe (Task 6)
SB_CURL="${SB_CURL:-curl}"                 # Homebrew installer fetch (Task 7)
SB_RSYNC="${SB_RSYNC:-rsync}"              # cross-fs prefix copy (Task 7)

log()  { printf 'synobrew: %s\n' "$*" >&2; }
warn() { printf 'synobrew: WARNING: %s\n' "$*" >&2; }
die()  { printf 'synobrew: ERROR: %s\n' "$*" >&2; exit 1; }
run()  { if $DRY_RUN; then printf '[dry-run] %s\n' "$*" >&2; else "$@"; fi; }

confirm() {
  # $1: prompt. Returns 0 to proceed. --yes / --dry-run auto-proceed.
  $ASSUME_YES && return 0
  $DRY_RUN && return 0
  printf 'synobrew: %s [y/N] ' "$1" >&2
  local reply; read -r reply
  case "$reply" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

usage() {
  cat <<'EOF'
Usage: install.sh [--dry-run] [--yes] [-h|--help]

Install or repair Homebrew (Linuxbrew) on Synology DSM 7.x.

  --dry-run   Print every privileged/mutating action without executing it.
  --yes       Skip the confirmation prompt (non-interactive).
  -h, --help  Show this help.

Run as a non-root user in the DSM 'administrators' group (has sudo).
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=true ;;
      --yes|-y) ASSUME_YES=true ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown argument: $1 (use --help)" ;;
    esac
    shift
  done
}

dsm_fields() {
  # Echoes "MAJOR MINOR PRODUCT" from the DSM VERSION file (0 0 unknown if absent).
  local maj=0 min=0 prod=unknown
  if [ -r "$SB_DSM_VERSION_FILE" ]; then
    # shellcheck source=/dev/null
    maj="$( . "$SB_DSM_VERSION_FILE" 2>/dev/null; echo "${majorversion:-0}" )"
    # shellcheck source=/dev/null
    min="$( . "$SB_DSM_VERSION_FILE" 2>/dev/null; echo "${minorversion:-0}" )"
    # shellcheck source=/dev/null
    prod="$( . "$SB_DSM_VERSION_FILE" 2>/dev/null; echo "${productversion:-unknown}" )"
  fi
  echo "$maj $min $prod"
}

preflight() {
  [ "$SB_EUID" -ne 0 ] || die "do not run as root; run as a non-root admin user (Homebrew refuses root)."

  local arch; arch="$(sb_classify_arch "$SB_UNAME_M")"
  case "$arch" in
    supported) log "architecture $SB_UNAME_M: supported." ;;
    warn) warn "architecture $SB_UNAME_M: supported but Linux bottles are thin; many formulae build from source and may OOM on low-RAM units." ;;
    blocked) die "architecture $SB_UNAME_M is not supported by Homebrew (need x86_64 or aarch64)." ;;
  esac

  read -r maj min prod <<EOF
$(dsm_fields)
EOF
  local tier; tier="$(sb_dsm_tier "$maj" "$min")"
  case "$tier" in
    ok) log "DSM $prod: supported." ;;
    warn) warn "DSM $prod: 7.1 is best-effort; 7.2+ recommended." ;;
    blocked) die "DSM $prod is too old; DSM 7.1+ required (7.2+ recommended)." ;;
  esac

  if [ ! -d "$SB_HOME" ]; then
    die "your home directory is missing ($SB_HOME). Enable Control Panel > User & Group > Advanced > User Home (homes live under $SB_HOMES_DIR), then re-run."
  fi

  if ! command -v "$SB_GIT" >/dev/null 2>&1; then
    warn "git not found. Install it via Package Center (SynoCommunity), or run 'brew install git' after setup. Continuing."
  fi

  if [ -x "$SB_LIBC" ]; then
    # Trailing `|| true`: sb_parse_glibc returns non-zero when libc emits no
    # parseable version (grep no-match under `pipefail`). The glibc check is
    # informational only (never a hard block), so it must not abort the
    # installer under `set -e`.
    local g; g="$(sb_parse_glibc "$("$SB_LIBC" 2>/dev/null || true)")" || true
    if [ -n "$g" ]; then
      log "glibc detected: $g (floor 2.13; informational)."
    fi
  fi
}

refuse_hidden_data() {
  # Stops before any change when the mount of the store would hide something that is not
  # synobrew's own: an old whole-homes bind, another disk or share, a mount of a different
  # store. synobrew does not unmount it, because that could drop a live share. Detected via
  # /proc/mounts because DSM's busybox ships no `mountpoint`. NOTE: a mounted PARENT (e.g.
  # /home) is normal on DSM and is deliberately NOT treated as an error.
  if sb_same_dir "$SB_PREFIX_MOUNT" "$SB_PREFIX_STORE"; then return; fi
  local dir old="${SB_PREFIX_MOUNT}/.linuxbrew"
  if [ -d "$SB_PREFIX_MOUNT" ] && { [ ! -r "$SB_PREFIX_MOUNT" ] || [ ! -x "$SB_PREFIX_MOUNT" ]; }; then
    die "synobrew cannot look into ${SB_PREFIX_MOUNT}, and its mount would hide what is in it. Look with: sudo ls -A ${SB_PREFIX_MOUNT}. If nobody uses it, unmount it or move it aside, and re-run."
  fi
  for dir in "$SB_PREFIX_MOUNT" "$old"; do
    if sb_is_mounted "$dir" "$SB_PROC_MOUNTS"; then
      die "a foreign filesystem is mounted at ${dir}; synobrew will not unmount an unknown mount for you. Unmount it manually (sudo umount ${dir}; your data stays at its source) and re-run."
    fi
  done
  # A folder that ls cannot read counts as full. A .linuxbrew can also be a link to a disk that is gone.
  if { [ -e "$old" ] || [ -L "$old" ]; } && [ ! -x "${old}/bin/brew" ] && [ -n "$(ls -A "$old" 2>&1)" ]; then
    die "${old} is there, but ${old}/bin/brew is missing or cannot run. synobrew would hide what is in it. Repair that Homebrew, or move it aside (sudo mv ${old} ${old}.old), and re-run."
  fi
  # The slash: the prefix can be a symlink. An older copy of a move (.linuxbrew.synobrew-old-*) is ours.
  if [ -n "$(find "${SB_PREFIX_MOUNT}/" -mindepth 1 -maxdepth 1 ! -name '.linuxbrew*' 2>/dev/null)" ]; then
    warn "the mount of synobrew will hide other files in ${SB_PREFIX_MOUNT}. They stay on the disk. Look with: ls -A ${SB_PREFIX_MOUNT}. If you need them, stop now and move them to another folder."
  fi
}

detect_state() {
  local brew_std=0 same=0 elsewhere=0
  [ -x "${SB_PREFIX_MOUNT}/.linuxbrew/bin/brew" ] && brew_std=1
  # "Managed" == our store is currently bind-mounted at the prefix. dev:inode
  # equality of the two paths is the ground truth (a bind mount makes them the
  # same directory) and works for bind mounts even on DSM's busybox userland,
  # which may not provide a working `mountpoint` — the old mountpoint-based check
  # reported "not mounted" on DSM and re-triggered migration on every re-run.
  if sb_same_dir "$SB_PREFIX_MOUNT" "$SB_PREFIX_STORE"; then same=1; fi
  # Foreign-prefix probe uses the injectable SB_BREW (not a bare `command -v
  # brew`) so tests can neutralize it (SB_BREW=$SANDBOX/no-such-brew); hosts
  # that already have Homebrew on PATH would otherwise flip fresh -> foreign-prefix.
  if [ "$brew_std" = 0 ] && command -v "$SB_BREW" >/dev/null 2>&1; then elsewhere=1; fi
  sb_classify_state "$brew_std" "$same" "$elsewhere"
}

SB_OWNER="${SB_OWNER:-$(id -un):$(id -gn)}"
SB_EPOCH="${SB_EPOCH:-$(date +%s)}"
# Sudo keep-alive refresh cadence (seconds). Injectable so tests can shrink it:
# the keep-alive's `sleep` is orphaned when we kill the subshell at exit, and a
# pipe-capturing harness (bats) waits on it — a low value keeps the suite fast.
SB_KEEPALIVE_INTERVAL="${SB_KEEPALIVE_INTERVAL:-50}"

apply_shims() {
  # A dry run starts the preview of restore.sh as the user. It only reads.
  local as_root="$SB_SUDO" flag=""
  if $DRY_RUN; then as_root=env flag="--dry-run"; fi
  # Pass SB_* through sudo via `sudo env ...`: sudo's default env_reset would
  # otherwise strip them and restore.sh would stop.
  "$as_root" env \
    SB_PREFIX_MOUNT="$SB_PREFIX_MOUNT" SB_PREFIX_STORE="$SB_PREFIX_STORE" \
    SB_OWNER="$SB_OWNER" SB_LDD="$SB_LDD" SB_OSRELEASE="$SB_OSRELEASE" \
    SB_LIBC="$SB_LIBC" SB_DSM_VERSION_FILE="$SB_DSM_VERSION_FILE" SB_MOUNT="$SB_MOUNT" \
    bash "${SCRIPT_DIR}/restore.sh" $flag
}

stop_if_in_use() {
  # Stops when a program can write in the folder $1: it has a file there open for writing, or it
  # works there, as a database does that opens its file only to save. A program that only reads
  # or runs from there can stay, for example the shell of the user. It asks as root, because a
  # service can have another user. It compares dev:inode and not the paths, because a container
  # or a bind mount of /home shows the same file at another path.
  local as_root="$SB_SUDO" pids pid users=""
  if $DRY_RUN; then as_root="env"; fi
  # First "<dev:inode> <process id>/..." for each link that is open for writing, then
  # "<dev:inode>" for each file in the folder. No file in the folder: the check did not work.
  # shellcheck disable=SC2016
  pids="$("$as_root" sh -c 'cd "$2" || exit 1
    if stat -c %i . >/dev/null 2>&1; then opt=-c name=%n; else opt=-f name=%N; fi
    find [0-9]*/cwd [0-9]*/fd -type l -perm -200 -exec stat -L "$opt" "%d:%i $name" {} + 2>/dev/null
    find "$1" -exec stat "$opt" %d:%i {} + 2>/dev/null; true' _ "$1" "$SB_PROC" | awk '
      NF > 1 { sub("/.*", "", $2); uses[$1] = uses[$1] " " $2; next }
      { files = 1 }
      $1 in uses { n = split(uses[$1], p, " "); for (i = 1; i <= n; i++) if (!seen[p[i]]++) print p[i] }
      END { exit !files }')" || die "cannot see which programs use $1. Your Homebrew did not move."
  for pid in $pids; do
    users="${users}${users:+, }$(cat "$SB_PROC/$pid/comm" 2>/dev/null || echo unknown) (process $pid)"
  done
  [ -z "$users" ] || die "these programs can write in $1: ${users}. Stop them (in a shell, leave the folder) and re-run install.sh. Your Homebrew did not move."
}

migrate_prefix() {
  # Copy the live prefix (seen through the current mount/dir) into the new store,
  # then re-point the mount. Safe: the logical path never changes.
  #
  # Deliberate, documented deviation from spec §4a's same-fs `mv` optimization:
  # we rsync FROM the mounted view instead of resolving the bind mount's real
  # backing dir and `mv`-ing it. This handles both the bind-mount and
  # plain-dir foreign cases with one code path and is easier to audit.
  local mnt="$SB_PREFIX_MOUNT" store="$SB_PREFIX_STORE"
  local old="${mnt}/.linuxbrew" new="${store}/.linuxbrew.synobrew-new" aside real pass
  aside="${old}.synobrew-old-${SB_EPOCH}"
  if command -v "$SB_PGREP" >/dev/null 2>&1; then
    "$SB_PGREP" -x brew >/dev/null 2>&1 && die "a 'brew' process is running; stop it and retry."
  else
    warn "cannot check for a running brew ($SB_PGREP unavailable); ensure no 'brew' process is active before continuing."
  fi
  [ ! -e "${store}/.linuxbrew" ] || die "target store ${store}/.linuxbrew already exists; move it aside and retry (never clobbered)."
  log "migrating existing prefix into ${store} (a DSM snapshot first is recommended)."
  # The copy has its own name until it is complete, and the next run goes on with it.
  # The second pass is short. It gets what changed during the first one.
  real="$(cd "$old" && pwd -P)"
  for pass in 1 2; do
    stop_if_in_use "$real"
    run mkdir -p "$new"
    # -aH (not -aHAX): a Linuxbrew prefix needs ownership/mode/hardlinks preserved,
    # not POSIX ACLs/xattrs — and DSM's stock rsync may lack -A/-X support.
    # With sudo, because only root can read the files of a service and keep their owner.
    run "$SB_SUDO" "$SB_RSYNC" -aH --numeric-ids --delete "${old}/" "${new}/" \
      || die "copy ${pass} of 2 failed. Your Homebrew did not move. Re-run install.sh to go on."
  done
  stop_if_in_use "$real"
  $DRY_RUN || [ -x "${new}/bin/brew" ] || die "migration copy failed: no brew at ${new}/bin/brew"
  run mv "$new" "${store}/.linuxbrew"
  # Now the copy must be on the disk: after a power cut, the rename below can be there and
  # the content of the new files not.
  run sync
  # The prefix is a plain directory (refuse_hidden_data stops at a mount). Move it aside; it
  # stays HIDDEN beneath the bind mount restore.sh adds. With sudo, because the installer of
  # Homebrew leaves the folder around it to root.
  if ! run "$SB_SUDO" mv "$old" "$aside"; then
    mv "${store}/.linuxbrew" "$new" || true
    die "cannot rename ${old}. Your Homebrew did not move. Re-run install.sh to go on."
  fi
  log "old prefix moved to ${aside}."
}

install_persistence() {
  # Reboot persistence is a self-contained INLINE mount command registered in the
  # DSM Task Scheduler (whose config is root-only) — NOT a script installed under
  # the user's home. This removes the "root runs a user-controllable file at boot"
  # attack surface entirely: root only runs a fixed command that bind-mounts the
  # user-owned prefix store (data, never executed). The ldd/os-release shims are
  # applied at install time (apply_shims) and survive plain reboots; a DSM *update*
  # that wipes them is recovered by re-running this installer.
  # pwd -P resolves the DSM homes symlink (/var/services/homes -> /volume1/homes)
  # so the baked path is stable at boot when root has no $HOME; fall back to the
  # literal path when the store doesn't exist yet (e.g. --dry-run).
  local abs_store; abs_store="$(cd "$SB_PREFIX_STORE" 2>/dev/null && pwd -P || echo "$SB_PREFIX_STORE")"
  print_boot_task_instructions "$abs_store"
}

print_boot_task_instructions() {
  # $1: physical absolute prefix-store path to bind-mount at boot.
  # The command has no "synobrew:" in front, because users paste the complete line.
  local quote="'\\''" store; store="${1//\'/$quote}"   # a quote in the path must not end the quotes around it
  cat >&2 <<EOF
synobrew: ---------------------------------------------------------------
synobrew: ONE MANUAL STEP — make the mount survive reboots:
synobrew:   DSM > Control Panel > Task Scheduler > Create > Triggered Task
synobrew:   > User-defined script.  User: root.  Event: Boot-up.
synobrew:   Run command (paste the complete next line):

mkdir -p ${SB_PREFIX_MOUNT} && mount -o bind '${store}' ${SB_PREFIX_MOUNT}

synobrew:   You have this task already? Its command must start with "mkdir". Correct it if not.
synobrew: ---------------------------------------------------------------
synobrew: (The command lives in DSM's root-only config — no script under your home
synobrew:  runs as root. After a DSM *update*, re-run this installer to restore the shims.)
EOF
}

maybe_install_brew() {
  if [ -x "${SB_PREFIX_MOUNT}/.linuxbrew/bin/brew" ]; then
    log "Homebrew already present; skipping installer."
    return
  fi
  if $DRY_RUN; then log "[dry-run] run official Homebrew installer from $SB_BREW_INSTALL_URL"; return; fi
  log "running official Homebrew installer..."
  # Fetch into a variable so a failed download aborts. A bare
  # `bash -c "$(curl ...)"` swallows curl's failure: on error curl prints
  # nothing, `bash -c ""` exits 0, and the install would falsely "succeed".
  local installer
  installer="$("$SB_CURL" -fsSL "$SB_BREW_INSTALL_URL")" || die "failed to fetch the Homebrew installer from $SB_BREW_INSTALL_URL"
  [ -n "$installer" ] || die "the Homebrew installer fetched from $SB_BREW_INSTALL_URL was empty"
  if $ASSUME_YES; then
    NONINTERACTIVE=1 /bin/bash -c "$installer"
  else
    /bin/bash -c "$installer"
  fi
}

sudo_keepalive() {
  $DRY_RUN && return 0
  "$SB_SUDO" -v || die "sudo authentication required (be an administrators-group user)."
  # Fully detach the keep-alive's descriptors: stdin/stdout/stderr to /dev/null
  # and close any inherited fd 3. The EXIT-trap kill reaps the subshell but not
  # its in-flight `sleep`, so an undetached sleep would keep a caller's pipe
  # open until it wakes — a pipe-capturing harness (e.g. bats, which uses fd 3)
  # then blocks ~50s at exit. Detaching lets the caller see EOF immediately.
  ( while true; do sleep "$SB_KEEPALIVE_INTERVAL"; "$SB_SUDO" -n true 2>/dev/null || exit; done ) </dev/null >/dev/null 2>&1 3>&- &
  SB_KEEPALIVE_PID=$!
  trap 'kill "$SB_KEEPALIVE_PID" 2>/dev/null || true' EXIT
}

_write_block() {
  # $1 rc file; remaining args = lines to place inside ONE managed block delimited
  # by `# synobrew start` / `# synobrew end`. Replaces the block where it stands, so a
  # line that needs brew (`exec fish`) stays below it. Without a block, appends one.
  # An entry of an older version (a bare `# synobrew` and the one line of ours below it)
  # counts as the block. Every other line stays, also one that equals ours. A marker that
  # marks nothing goes. Returns 1 when it cannot write, and then the file keeps its content.
  local rc="$1"; shift
  log "lines for $rc:"; printf '  %s\n' "$@" >&2
  if $DRY_RUN; then log "[dry-run] write # synobrew block ($# line(s)) to $rc"; return; fi
  mkdir -p "$(dirname "$rc")"
  [ -e "$rc" ] || touch "$rc"   # not ": >", which ends the script when sh runs it
  # Write a copy, then rename it: after a full disk or a lost connection, the old file is
  # still complete. A rename is one step only inside one file system, so the copy stands
  # next to the real file.
  local file tmp block; file="$(readlink -f "$rc")"; tmp="${file}.synobrew.tmp.$$"   # a symlink stays
  {
    (umask 0; cp "$file" "$tmp") &&   # same mode. Not cp -p: its chmod drops the ACL of DSM
    block="$(printf '%s\n' '# synobrew start' "$@" '# synobrew end')" &&
    BLOCK="$block" awk '
      # Read the file only once: another run can replace it between two reads. So put the
      # lines in a list, where each complete block and each old entry is one item.
      BEGIN { block = ENVIRON["BLOCK"] }
      /^# synobrew start$/ { start = n + 1; next }
      /^# synobrew end$/   { if (start) { n = start; line[n] = block; start = 0 }; next }
      /^# synobrew$/       { old = NR + 1; next }
      # An old entry counts only as old versions wrote it. When the user edited it, it stays.
      NR == old && (/^eval "\$\(\/[^ ]*\/brew shellenv\)"$/ || /^\/[^ ]*\/brew shellenv fish \| source$/ ||
        /^(export|set -gx) HOMEBREW_(TEMP|NO_SANDBOX_LINUX|GIT_PATH)[= ]"[^"]*"$/) { line[++n] = block; next }
      NR == old            { line[++n] = "# synobrew" }   # a comment of the user, not our marker
                           { line[++n] = $0 }
      END {   # print one block: the first, or a new one at the end
        line[++n] = block
        for (i = 1; i <= n; i++) if (line[i] != block || !placed++) print line[i]
      }
    ' "$file" | cat > "$tmp" &&   # cat reports a full disk, BusyBox awk does not
    mv -f "$tmp" "$file"
  } || { rm -f "$tmp"; return 1; }
  log "wrote # synobrew block to $rc"
}

persist_shellenv() {
  local brew_bin="${SB_PREFIX_MOUNT}/.linuxbrew/bin/brew"

  # Homebrew resets its own PATH to /usr/bin:/bin:/usr/sbin:/sbin — dropping
  # /usr/local/bin, where DSM/SynoCommunity keeps git — so it cannot see a system
  # git that install.sh itself found. HOMEBREW_GIT_PATH survives brew's env filter
  # and is consumed without a PATH lookup, so set it when the system git meets
  # Homebrew's 2.7.0 floor; otherwise point the user at `brew install git`.
  local git_path git_ver set_git_path=false
  git_path="$(command -v "$SB_GIT" 2>/dev/null || true)"
  if [ -n "$git_path" ]; then
    git_ver="$("$SB_GIT" --version 2>/dev/null | grep -Eo '[0-9]+\.[0-9]+' | head -n1 || true)"
    if [ -n "$git_ver" ] && sb_version_ge "$git_ver" "2.7"; then
      set_git_path=true
    else
      warn "system git ($git_path) is older than Homebrew's 2.7.0 minimum; run 'brew install git' after setup."
    fi
  else
    warn "no system git found; run 'brew install git' after setup (Homebrew needs git >= 2.7.0)."
  fi

  # Which shells to configure: the login shell ($SHELL) PLUS the interactive shell
  # (on DSM $SHELL is the passwd shell — often /bin/sh — even when the user runs
  # fish on top), detected from the parent process and any existing fish config
  # dir. Writing to each means brew loads whichever shell the user actually opens.
  local login_shell interactive_shell
  login_shell="$(sb_shell_from_path "${SHELL:-/bin/sh}")"
  interactive_shell="$(sb_shell_from_path "${SB_PARENT_COMM#-}")"
  local -a shells=("$login_shell")
  if [ "$interactive_shell" != other ] && [ "$interactive_shell" != "$login_shell" ]; then
    shells+=("$interactive_shell")
  fi
  if [ -d "$SB_HOME/.config/fish" ]; then
    case " ${shells[*]} " in *" fish "*) ;; *) shells+=(fish) ;; esac
  fi

  run mkdir -p "$SB_HOME/tmp"
  # HOMEBREW_TEMP must not be world-writable without the sticky bit (brew doctor
  # flags it, and it's a real security nit on a shared FS). mkdir's mode follows
  # the ambient umask — world-writable on DSM — so take the write bits of group and
  # others away. On DSM a new dir then gets 1755, matching Homebrew's own
  # `install -d -m 1755` advice. A ~/tmp that the user made private stays private.
  run chmod go-w,+t "$SB_HOME/tmp"
  # Versions before the conf.d drop-in wrote to config.fish, which fish reads last. Look at the
  # line below the marker too: the user can write the same comment above a line of their own.
  if awk '/^# synobrew$/ { old = NR + 1 }
          NR == old && /^(\/.*brew shellenv fish|set -gx HOMEBREW_(TEMP|NO_SANDBOX_LINUX|GIT_PATH)) / { found = 1 }
          END { exit !found }' "$SB_HOME/.config/fish/config.fish" 2>/dev/null; then
    warn "$SB_HOME/.config/fish/config.fish has '# synobrew' entries of an older version, and they override the new ones. Delete each marker and the line below it."
  fi
  local sh rc written="" failed=""
  for sh in "${shells[@]}"; do
    rc="$(sb_rc_file "$sh" "$SB_HOME")"
    # Build the managed block. HOMEBREW_TEMP keeps Homebrew's large temp writes off
    # DSM's ~2.4 GB system partition. Not HOMEBREW_NO_SANDBOX_LINUX, as older versions did:
    # Homebrew 7 deprecated it, and a later release stops with an error when it is set.
    local -a block=("$(sb_shellenv_line "$sh" "$brew_bin")")
    block+=("$(sb_env_line "$sh" HOMEBREW_TEMP "$SB_HOME/tmp")")
    if $set_git_path; then
      block+=("$(sb_env_line "$sh" HOMEBREW_GIT_PATH "$git_path")")
    fi
    if _write_block "$rc" "${block[@]}"; then written="$written $rc"; else failed="$failed $rc"; fi
  done
  [ -z "$failed" ] || die "cannot write:${failed} (not changed). Add the printed lines by hand."
  log "shell env persisted in:${written} (open a new shell or source it)."
  log "configured shell(s): ${shells[*]} — if you use a different shell, add the printed lines to its rc."
}

verify_and_summary() {
  local brew_bin="${SB_PREFIX_MOUNT}/.linuxbrew/bin/brew"
  if ! $DRY_RUN && [ -x "$brew_bin" ]; then
    "$brew_bin" --version 2>/dev/null | head -n1 || true
  fi
  log "Homebrew is installed at ${SB_PREFIX_MOUNT}/.linuxbrew."
  # Deliberately NOT running `brew doctor` here: at install time the shellenv is
  # written but not yet sourced, so doctor emits PATH/"bin not found" warnings that
  # vanish in a fresh shell; and on DSM it always reports the Tier-2 (old glibc) and
  # missing-sandbox notes. Framing those as expected beats ending on a
  # wall of alarming-but-benign red.
  cat >&2 <<EOF
synobrew: ---------------------------------------------------------------
synobrew: NEXT: open a new shell (or source your rc) so 'brew' is on PATH.
synobrew: These are EXPECTED on Synology — not errors:
synobrew:   - "Tier 2" / "glibc too old": Homebrew installs its own glibc (a bottle). Normal on DSM.
synobrew:   - "Sandbox unavailable: ... without sandboxing": DSM kernels are too old for Homebrew's
synobrew:     sandbox (Landlock). Homebrew works without it. Ignore the advice to upgrade the kernel.
synobrew:   - PATH / "bin not found" warnings: clear once a new shell sources your rc.
synobrew: For a real health check, run 'brew doctor' yourself in a fresh shell.
synobrew: ---------------------------------------------------------------
EOF
  if [ "$(sb_classify_arch "$SB_UNAME_M")" = warn ]; then
    log "on $SB_UNAME_M many formulae build from source — run 'brew install gcc' first so builds have a compiler."
  fi
  log "done. Remember: after a DSM *update*, re-run this installer (it is idempotent)."
}

main() {
  parse_args "$@"
  preflight
  log "preflight passed."
  refuse_hidden_data
  local state; state="$(detect_state)"
  log "state: $state"

  case "$state" in
    foreign-prefix)
      warn "an existing Homebrew was found at a non-standard prefix. It is NOT safe to relocate (bottles are path-specific)."
      confirm "install a fresh Homebrew at the standard prefix alongside it?" || die "aborted by user."
      ;;
    foreign-backing)
      warn "an existing Homebrew prefix will be RELOCATED: its contents under ${SB_PREFIX_MOUNT}/.linuxbrew are copied into ${SB_PREFIX_STORE} (the logical path is unchanged). A DSM snapshot first is recommended."
      confirm "proceed — move the prefix data to ${SB_PREFIX_STORE} and change /usr/bin/ldd, /etc/os-release, ${SB_PREFIX_MOUNT}, and your shell rc?" \
        || die "aborted by user."
      ;;
    *)
      confirm "proceed with synobrew ($state) — will change /usr/bin/ldd, /etc/os-release, ${SB_PREFIX_MOUNT}, and your shell rc?" \
        || die "aborted by user."
      ;;
  esac

  sudo_keepalive
  [ "$state" = "foreign-backing" ] && migrate_prefix
  apply_shims || die "the changes as root failed (see above). Until they succeed, Homebrew can be missing at ${SB_PREFIX_MOUNT}. Keep this session open, repair the cause, and re-run install.sh."
  if [ "$state" = foreign-backing ]; then
    local aside="${SB_PREFIX_MOUNT}/.linuxbrew.synobrew-old-${SB_EPOCH}"
    log "the old prefix ${aside} is now HIDDEN beneath the new bind mount. To remove it later: sudo umount ${SB_PREFIX_MOUNT} && sudo rm -rf ${aside} (then reboot or re-run install.sh)."
  fi
  install_persistence
  maybe_install_brew
  persist_shellenv
  verify_and_summary
}

main "$@"
