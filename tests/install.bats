#!/usr/bin/env bats

setup() {
  SB_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  SANDBOX="$(mktemp -d)"
  mkdir -p "$SANDBOX/etc.defaults" "$SANDBOX/home"
  printf 'majorversion="7"\nminorversion="2"\nproductversion="7.2.1"\n' > "$SANDBOX/etc.defaults/VERSION"
  # Common env for a healthy x86_64 DSM 7.2 sandbox, non-root.
  export SB_HOME="$SANDBOX/home"
  export SB_DSM_VERSION_FILE="$SANDBOX/etc.defaults/VERSION"
  export SB_HOMES_DIR="$SANDBOX/home"
  export SB_UNAME_M="x86_64"
  export SB_EUID="1000"
  export SB_LIBC="/no/libc"
  export SB_PREFIX_MOUNT="$SANDBOX/home_linuxbrew"
  export SB_PREFIX_STORE="$SANDBOX/store"
  export SB_BREW="$SANDBOX/no-such-brew"
  export SB_LDD="$SANDBOX/ldd" SB_OSRELEASE="$SANDBOX/os-release"   # a dry run reads them too
  export SB_PROC="$SANDBOX/proc"; mkdir "$SB_PROC"   # no programs, unless a test adds one with _program
  export SB_KEEPALIVE_INTERVAL=1   # keep the sudo keep-alive's orphaned sleep short so bats doesn't block on it
  # Pin shell + git detection so persist_shellenv is hermetic (never reads the host's
  # $SHELL, parent process, or git).
  export SHELL="/bin/bash"
  export SB_PARENT_COMM="bash"
  printf '#!/bin/sh\necho "git version 2.40.1"\n' > "$SANDBOX/git-stub"
  chmod +x "$SANDBOX/git-stub"; export SB_GIT="$SANDBOX/git-stub"
}

teardown() { rm -rf "$SANDBOX"; }

@test "install.sh starts in a fresh clone, as the README says" {
  run "$SB_ROOT/install.sh" --help
  [ "$status" -eq 0 ]
}

@test "install.sh --help exits 0 and prints usage" {
  run bash "$SB_ROOT/install.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: install.sh"* ]]
}

@test "install.sh rejects unknown arg" {
  run bash "$SB_ROOT/install.sh" --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"unknown argument"* ]]
}

@test "preflight aborts as root" {
  SB_EUID=0 run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"do not run as root"* ]]
}

@test "preflight blocks 32-bit arch" {
  SB_UNAME_M=armv7l run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"not supported"* ]]
}

@test "preflight blocks old DSM" {
  printf 'majorversion="6"\nminorversion="2"\nproductversion="6.2"\n' > "$SANDBOX/etc.defaults/VERSION"
  run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"too old"* ]]
}

@test "preflight passes on healthy x86_64 DSM 7.2 (dry-run)" {
  run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"preflight passed"* ]]
}

@test "preflight warns on aarch64 but proceeds" {
  SB_UNAME_M=aarch64 run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"build from source"* ]]
}

@test "preflight logs glibc when libc reports a version (informational, non-fatal)" {
  printf '#!/bin/sh\necho "GNU C Library (GNU libc) stable release version 2.36."\n' > "$SANDBOX/libc"
  chmod +x "$SANDBOX/libc"
  SB_LIBC="$SANDBOX/libc" run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"glibc detected: 2.36"* ]]
  [[ "$output" == *"preflight passed"* ]]
}

@test "preflight does not abort when libc reports no version (set -e safe)" {
  printf '#!/bin/sh\necho "no version token here"\n' > "$SANDBOX/libc"
  chmod +x "$SANDBOX/libc"
  SB_LIBC="$SANDBOX/libc" run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" != *"glibc detected"* ]]
  [[ "$output" == *"preflight passed"* ]]
}

@test "preflight stops when the DSM version file is missing" {
  SB_DSM_VERSION_FILE="$SANDBOX/no-such-file" run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"too old"* ]]
}

@test "preflight warns on DSM 7.1 and proceeds" {
  printf 'majorversion="7"\nminorversion="1"\nproductversion="7.1.1"\n' > "$SB_DSM_VERSION_FILE"
  run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"7.1 is best-effort"* ]]
}

@test "preflight stops when the home folder is missing" {
  SB_HOME="$SANDBOX/no-such-home" run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"Enable Control Panel > User & Group"* ]]
}

@test "preflight warns when git is missing and proceeds" {
  SB_GIT="$SANDBOX/no-such-git" run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"git not found"* ]]
}

@test "detect_state: fresh when nothing present" {
  run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"state: fresh"* ]]
}

@test "detect_state: managed when the store is mounted at the prefix (dev:inode match, no mountpoint)" {
  # Regression: a re-run of a synobrew-managed install must be detected as 'managed',
  # NOT re-migrated. A live bind mount makes the prefix and the store the same
  # directory (identical dev:inode); model that with a single shared path — a real
  # bind mount needs root and isn't available in CI, and a symlink isn't portable
  # (BSD stat doesn't follow a final-component symlink). This exercises the dev:inode
  # check that replaced the DSM-unreliable `mountpoint` probe.
  mkdir -p "$SANDBOX/managed/.linuxbrew/bin"
  printf '#!/bin/sh\necho brew\n' > "$SANDBOX/managed/.linuxbrew/bin/brew"
  chmod +x "$SANDBOX/managed/.linuxbrew/bin/brew"
  export SB_PREFIX_MOUNT="$SANDBOX/managed"
  export SB_PREFIX_STORE="$SANDBOX/managed"
  run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"state: managed"* ]]
  [[ "$output" != *"RELOCATED"* ]]   # must NOT attempt migration
}

@test "detect_state: foreign-backing when a real (unmounted) prefix exists" {
  export SB_PREFIX_MOUNT="$SANDBOX/home_linuxbrew"
  export SB_PREFIX_STORE="$SANDBOX/store"
  mkdir -p "$SB_PREFIX_MOUNT/.linuxbrew/bin"
  cat > "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew" <<'SH'
#!/bin/sh
echo "Homebrew 4.x"
SH
  chmod +x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
  run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"state: foreign-backing"* ]]
}

# Helper: a full hermetic sandbox — sudo is a no-op passthrough, mount/rsync/curl
# are stubs, and Homebrew's installer is a local stub script (no network, no
# real /home/linuxbrew, no real brew).
_old_prefix() {
  # A Homebrew that is a plain folder at the prefix, thus one that synobrew moves.
  mkdir -p "$SB_PREFIX_MOUNT/.linuxbrew/bin" "$SB_PREFIX_MOUNT/.linuxbrew/var/db"
  printf "#!/bin/sh\necho brew\n" > "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"; chmod +x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
}

_program() {
  # $1 process id, $2 name, $3 the link in its /proc folder that leads into the old prefix
  # It leads there by another path, as in a container or when /home is a bind mount.
  mkdir -p "$SB_PROC/$1/fd"; echo "$2" > "$SB_PROC/$1/comm"
  ln -sfn "$SB_PREFIX_MOUNT/.linuxbrew" "$SANDBOX/other-path"
  ln -s "$SANDBOX/other-path/var/db" "$SB_PROC/$1/$3"
}

_full_sandbox_env() {
  export SB_PREFIX_MOUNT="$SANDBOX/home_linuxbrew"
  export SB_PREFIX_STORE="$SANDBOX/store"
  export SB_LIBC="/no/libc"
  export SB_BREW="$SANDBOX/no-such-brew"      # nothing "elsewhere" unless a test sets it
  # SHELL / SB_PARENT_COMM / SB_GIT (a new-enough git stub) are pinned in setup().
  # Tests override SB_GIT for old/absent-git cases.

  # sudo stub: writes down each call, and passes on only what stands on the command line,
  # as the env_reset of the real one does. MOUNT_LOG is for the mount stub.
  cat > "$SANDBOX/sudo" <<SH
#!/bin/sh
echo "\$*" >> "$SANDBOX/sudo.log"
case "\$1" in -v|-k) exit 0 ;; -n) shift ;; esac
exec env -i PATH="\$PATH" MOUNT_LOG="$SANDBOX/mount.log" "\$@"
SH
  chmod +x "$SANDBOX/sudo"; export SB_SUDO="$SANDBOX/sudo"

  # mount stub: records args AND emulates the bind by mirroring SRC into DST,
  # so code that reads the "mounted" prefix (maybe_install_brew) sees it.
  # restore.sh calls: mount -o bind SRC DST
  cat > "$SANDBOX/mount-stub" <<'SH'
#!/bin/sh
echo "MOUNT $*" >> "$MOUNT_LOG"
if [ "$1" = "-o" ] && [ "$2" = "bind" ] && [ -d "$3" ]; then
  mkdir -p "$4"
  cp -R "$3/." "$4/" 2>/dev/null || true
fi
SH
  chmod +x "$SANDBOX/mount-stub"
  export MOUNT_LOG="$SANDBOX/mount.log"; export SB_MOUNT="$SANDBOX/mount-stub"

  # rsync stub: portable copy (macOS openrsync rejects -aHAX). Last two
  # non-flag args are SRC/ and DST/ (rsync's own convention: source then dest).
  cat > "$SANDBOX/rsync-stub" <<'SH'
#!/bin/sh
src=""; dst=""
for a in "$@"; do
  case "$a" in
    -*) continue ;;
  esac
  src="$dst"
  dst="$a"
done
mkdir -p "$dst"
cp -R "${src}." "$dst" 2>/dev/null || true
SH
  chmod +x "$SANDBOX/rsync-stub"; export SB_RSYNC="$SANDBOX/rsync-stub"

  # installer stub: fetched via SB_CURL, run by /bin/bash -c; creates brew AT THE MOUNT.
  cat > "$SANDBOX/brew-install.sh" <<SH
#!/bin/sh
mkdir -p "$SB_PREFIX_MOUNT/.linuxbrew/bin"
cat > "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew" <<'BREW'
#!/bin/sh
echo "Homebrew (synobrew test stub) 4.x"
BREW
chmod +x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
SH
  chmod +x "$SANDBOX/brew-install.sh"
  export SB_BREW_INSTALL_URL="$SANDBOX/brew-install.sh"

  # SB_CURL stub: ignore flags, cat the local "URL" (the installer path) to stdout.
  cat > "$SANDBOX/curl-stub" <<'SH'
#!/bin/sh
for last in "$@"; do :; done          # last arg = the URL == local installer path
cat "$last"
SH
  chmod +x "$SANDBOX/curl-stub"; export SB_CURL="$SANDBOX/curl-stub"

  # pgrep stub: report no running 'brew' (deterministic; never read the host's
  # process table, which would make the migrate tests host-dependent).
  printf '#!/bin/sh\nexit 1\n' > "$SANDBOX/pgrep-none"; chmod +x "$SANDBOX/pgrep-none"
  export SB_PGREP="$SANDBOX/pgrep-none"

  # Empty /proc/mounts by default: nothing is mounted, so migrate never refuses.
  # The "foreign mount at the prefix" test overrides this with a populated file.
  : > "$SANDBOX/proc-mounts"; export SB_PROC_MOUNTS="$SANDBOX/proc-mounts"
}

@test "fresh install (dry-run) reports all planned actions" {
  _full_sandbox_env
  run bash "$SB_ROOT/install.sh" --dry-run --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"state: fresh"* ]]
  [[ "$output" == *"[dry-run]"* ]]
  [[ "$output" == *"Task Scheduler"* ]]
  [[ "$output" == *"official Homebrew installer"* ]]
  # Boot task is an inline mount command (no installed script). Under --dry-run
  # the store dir is absent, so the path falls back to the literal store.
  [[ "$output" == *"mount -o bind '$SB_PREFIX_STORE' $SB_PREFIX_MOUNT"* ]]
}

@test "install.sh --dry-run previews each root step, without sudo and without a change" {
  _full_sandbox_env
  printf "#!/bin/sh\ntouch %s/sudo-was-called\n" "$SANDBOX" > "$SB_SUDO"
  echo ORIGINAL > "$SB_OSRELEASE"; echo BROKEN > "$SB_LDD"
  local before; before="$(ls "$SANDBOX")"
  run bash "$SB_ROOT/install.sh" --dry-run --yes
  [ "$status" -eq 0 ]
  local step
  for step in "mkdir -p $SB_PREFIX_MOUNT" "$SB_MOUNT -o bind $SB_PREFIX_STORE $SB_PREFIX_MOUNT" \
    "chown $(id -un):$(id -gn) $SB_PREFIX_MOUNT" "chown $(id -un):$(id -gn) $SB_PREFIX_STORE" \
    "cp -a $SB_LDD $SB_LDD.synobrew.bak-" "write shim -> $SB_LDD" \
    "cp -a $SB_OSRELEASE $SB_OSRELEASE.synobrew.bak-" "write shim -> $SB_OSRELEASE" "mkdir -p $SB_HOME/tmp"; do
    [[ "$output" == *"[dry-run] $step"* ]]
  done
  [[ "$output" != *"bind-mounted"* ]]            # a preview does not say that it did something
  [[ "$output" != *"restore complete"* ]]
  [ "$(ls "$SANDBOX")" = "$before" ]
  [ "$(cat "$SB_LDD" "$SB_OSRELEASE")" = "$(printf "BROKEN\nORIGINAL")" ]
}

@test "fresh install (real, sandboxed) installs via the stub + writes persistence + shellenv" {
  _full_sandbox_env
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"state: fresh"* ]]
  [ -x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew" ]
  [[ "$output" == *"mount -o bind"* ]]      # inline boot task printed (no installed script)
  [[ "$output" == *"$SB_PREFIX_MOUNT"* ]]
  [ -d "$SB_PREFIX_STORE" ]                  # store created (and chowned user-owned)
  grep -q 'brew shellenv' "$SB_HOME/.profile"
  grep -q 'HOMEBREW_TEMP' "$SB_HOME/.profile"
  [[ "$output" == *"You have this task already? Its command must start with \"mkdir\"."* ]]
}

@test "the printed boot command mounts the store when the complete line is pasted" {
  _full_sandbox_env
  export SB_PREFIX_STORE="$SANDBOX/homes of o'brien/store"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  local line; line="$(grep 'mount -o bind' <<< "$output")"
  # After a restart the mount is gone. The Task Scheduler then runs what the user pasted.
  rm -r "$SB_PREFIX_MOUNT"; mkdir "$SANDBOX/bin"
  printf '#!/bin/sh\nprintf "%%s|" "$@" > "%s"\n' "$SANDBOX/args" > "$SANDBOX/bin/mount"; chmod +x "$SANDBOX/bin/mount"
  PATH="$SANDBOX/bin:$PATH" sh -c "$line"
  [ "$(cat "$SANDBOX/args")" = "-o|bind|$(cd "$SB_PREFIX_STORE" && pwd -P)|$SB_PREFIX_MOUNT|" ]
  [ -d "$SB_PREFIX_MOUNT" ]
}

@test "fresh install aborts (no silent success) if the Homebrew installer fetch fails" {
  _full_sandbox_env
  printf '#!/bin/sh\nexit 22\n' > "$SANDBOX/curl-fail"; chmod +x "$SANDBOX/curl-fail"
  export SB_CURL="$SANDBOX/curl-fail"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed to fetch"* ]]
  [ ! -x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew" ]   # no phantom brew
  [[ "$output" != *"done."* ]]                       # never reports success
}

@test "install.sh leaves the two system files to restore.sh, which backs up an original once" {
  _full_sandbox_env
  echo ORIGINAL > "$SB_OSRELEASE"
  printf '#!/bin/sh\necho "ldd (GNU libc) 2.31"\n' > "$SB_LDD"; chmod +x "$SB_LDD"; cp "$SB_LDD" "$SANDBOX/ldd.before"
  local i
  for i in 1 2; do
    run bash "$SB_ROOT/install.sh" --yes
    [ "$status" -eq 0 ]
    [ "$(cat "$SB_OSRELEASE".synobrew.bak-*)" = ORIGINAL ]   # one backup, also after the second run
  done
  cmp "$SANDBOX/ldd.before" "$SB_LDD"                          # it prints a version, thus it stays
  [ -z "$(compgen -G "$SB_LDD.synobrew.bak-*")" ]            # and needs no backup
}

@test "install.sh changes nothing unless the user answers yes" {
  _full_sandbox_env
  local answer before; before="$(ls -A "$SANDBOX" "$SB_HOME")"
  for answer in n '' maybe; do
    run bash "$SB_ROOT/install.sh" <<< "$answer"
    [ "$status" -eq 1 ]
    [[ "$output" == *"aborted by user"* ]]
    [ "$(ls -A "$SANDBOX" "$SB_HOME")" = "$before" ]   # no sudo.log and no mount.log either
  done
  run bash "$SB_ROOT/install.sh" <<< y
  [ "$status" -eq 0 ]
}

@test "install.sh asks for sudo first, and stops when sudo fails" {
  _full_sandbox_env
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SANDBOX/sudo.log")" = -v ]
  rm "$MOUNT_LOG"; printf '#!/bin/sh\nexit 1\n' > "$SB_SUDO"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"sudo authentication required"* ]]
  [ ! -e "$MOUNT_LOG" ]
}

@test "install.sh refreshes sudo while the installer runs, and not after its own end" {
  _full_sandbox_env
  export SB_KEEPALIVE_INTERVAL=0.1
  # An installer that waits until sudo was refreshed twice, for 10 seconds at most.
  cat >> "$SB_BREW_INSTALL_URL" <<SH
i=0; while [ "\$(grep -c '^-n true' "$SANDBOX/sudo.log")" -lt 2 ] && [ \$i -lt 100 ]; do sleep 0.1; i=\$((i + 1)); done
SH
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  sleep 0.3
  local n; n="$(grep -c '^-n true' "$SANDBOX/sudo.log")"
  [ "$n" -ge 2 ]
  sleep 0.5
  [ "$(grep -c '^-n true' "$SANDBOX/sudo.log")" -eq "$n" ]
}

@test "install.sh runs restore.sh through sudo with each of its values" {
  _full_sandbox_env
  export SB_OWNER; SB_OWNER="$(id -un):$(id -gn)"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  local call v; call="$(grep 'restore\.sh' "$SANDBOX/sudo.log")"
  for v in SB_PREFIX_MOUNT SB_PREFIX_STORE SB_OWNER SB_LDD SB_OSRELEASE SB_LIBC SB_DSM_VERSION_FILE SB_MOUNT; do
    [[ " $call " == *" $v=${!v} "* ]]
  done
}

@test "install.sh mounts the store before the installer of Homebrew runs" {
  _full_sandbox_env
  printf 'echo INSTALLER >> "%s"\n' "$MOUNT_LOG" >> "$SB_BREW_INSTALL_URL"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(cut -d' ' -f1 "$MOUNT_LOG" | tr '\n' ' ')" = "MOUNT INSTALLER " ]
}

@test "install.sh prints a boot command with the physical path of the store" {
  _full_sandbox_env
  mkdir "$SANDBOX/volume1"; ln -s volume1 "$SANDBOX/homes"     # DSM: /var/services/homes -> /volume1/homes
  export SB_PREFIX_STORE="$SANDBOX/homes/store"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"mkdir -p $SB_PREFIX_MOUNT && mount -o bind '$(cd "$SANDBOX/volume1/store" && pwd -P)' $SB_PREFIX_MOUNT"* ]]
}

@test "the installer of Homebrew asks no questions with --yes, and only then" {
  _full_sandbox_env
  printf 'echo "NONINTERACTIVE=${NONINTERACTIVE:-}." >> "%s"\n' "$SANDBOX/installer.log" >> "$SB_BREW_INSTALL_URL"
  bash "$SB_ROOT/install.sh" --yes
  rm -r "$SB_PREFIX_MOUNT" "$SB_PREFIX_STORE"
  bash "$SB_ROOT/install.sh" <<< y
  [ "$(cat "$SANDBOX/installer.log")" = "$(printf 'NONINTERACTIVE=1.\nNONINTERACTIVE=.')" ]
}

@test "fresh install aborts when the fetched Homebrew installer is empty" {
  _full_sandbox_env
  : > "$SB_BREW_INSTALL_URL"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"was empty"* ]]
}

@test "install.sh does not run the installer when Homebrew is there" {
  _full_sandbox_env
  bash "$SB_ROOT/install.sh" --yes
  SB_CURL="$SANDBOX/no-such-curl" run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
}

@test "shellenv is idempotent across two runs" {
  _full_sandbox_env
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(grep -c 'brew shellenv' "$SB_HOME/.profile")" -eq 1 ]
}

@test "migrate copies an existing prefix into the new store" {
  _full_sandbox_env
  # Existing (unmounted, real-dir) prefix at the mount path -> foreign-backing.
  mkdir -p "$SB_PREFIX_MOUNT/.linuxbrew/bin"
  printf '#!/bin/sh\necho brew\n' > "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
  chmod +x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
  echo "payload" > "$SB_PREFIX_MOUNT/.linuxbrew/marker.txt"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"state: foreign-backing"* ]]
  [[ "$output" == *"RELOCATED"* ]]   # the confirm discloses the prefix data move (spec §4.4)
  [ -x "$SB_PREFIX_STORE/.linuxbrew/bin/brew" ]
  grep -q payload "$SB_PREFIX_STORE/.linuxbrew/marker.txt"
  compgen -G "$SB_PREFIX_MOUNT/.linuxbrew.synobrew-old-*" > /dev/null
  [[ "$output" == *"re-run install.sh"* ]]   # not restore.sh, which does not run by hand
}

@test "migrate refuses to clobber a non-empty target store" {
  _full_sandbox_env
  mkdir -p "$SB_PREFIX_MOUNT/.linuxbrew/bin" "$SB_PREFIX_STORE/.linuxbrew"
  printf '#!/bin/sh\necho brew\n' > "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
  chmod +x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"already exists"* ]]
}

@test "install.sh stops before any change when a mount that is not its own is at the prefix, with or without a brew" {
  _full_sandbox_env
  mkdir -p "$SB_PREFIX_MOUNT"; echo photo > "$SB_PREFIX_MOUNT/data"
  echo "/dev/x $SB_PREFIX_MOUNT ext4 rw 0 0" > "$SB_PROC_MOUNTS"
  local brew before
  for brew in without with; do
    [ "$brew" = without ] || _old_prefix
    before="$(ls -AR "$SANDBOX")"
    run bash "$SB_ROOT/install.sh" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"foreign filesystem is mounted at $SB_PREFIX_MOUNT;"* ]]
    [ "$(ls -AR "$SANDBOX")" = "$before" ]   # no sudo.log and no mount.log either
  done
}

@test "install.sh finds the foreign mount also when /home is a symlink, with a space in the real path" {
  _full_sandbox_env
  mkdir -p "$SANDBOX/volume1/my homes/linuxbrew"; ln -s "volume1/my homes" "$SANDBOX/home-link"
  export SB_PREFIX_MOUNT="$SANDBOX/home-link/linuxbrew"
  local real; real="$(cd "$SB_PREFIX_MOUNT" && pwd -P)"
  printf '/dev/x %s ext4 rw 0 0\n' "${real/ /\\040}" > "$SB_PROC_MOUNTS"   # /proc/mounts has the real path, and writes a space as \040
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"foreign filesystem is mounted at"* ]]
  [ ! -e "$SANDBOX/sudo.log" ]
}

@test "install.sh goes on when its own store is mounted, also after a first install that stopped early" {
  _full_sandbox_env
  export SB_PREFIX_STORE="$SB_PREFIX_MOUNT"   # a bind mount makes both paths the same folder
  mkdir -p "$SB_PREFIX_MOUNT/.linuxbrew/Homebrew"
  echo "/dev/x $SB_PREFIX_MOUNT ext4 rw 0 0" > "$SB_PROC_MOUNTS"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ -x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew" ]
}

@test "install.sh stops before any change when a damaged Homebrew is at the prefix" {
  _full_sandbox_env
  local old="$SB_PREFIX_MOUNT/.linuxbrew" damage before
  for damage in 'rm "$old/bin/brew"' 'chmod -x "$old/bin/brew"' 'mv "$old" "$SANDBOX/other-disk"; ln -s not-mounted "$old"'; do
    [ -L "$old" ] || _old_prefix
    eval "$damage"
    before="$(ls -lAR "$SANDBOX")"
    run bash "$SB_ROOT/install.sh" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"$old/bin/brew is missing or cannot run"* ]]
    [ "$(ls -lAR "$SANDBOX")" = "$before" ]   # no sudo.log and no mount.log either
  done
}

@test "install.sh goes on when the folder .linuxbrew is empty" {
  _full_sandbox_env
  mkdir -p "$SB_PREFIX_MOUNT/.linuxbrew"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
}

@test "install.sh says so before its mount hides other files at the prefix" {
  _full_sandbox_env
  mkdir -p "$SB_PREFIX_MOUNT/.linuxbrew.synobrew-old-1"   # synobrew hides the old copy of a move on purpose
  run bash "$SB_ROOT/install.sh" <<< n
  [[ "$output" != *"will hide"* ]]
  echo photo > "$SB_PREFIX_MOUNT/photo"
  run bash "$SB_ROOT/install.sh" <<< n
  [ "$status" -eq 1 ]
  [[ "$output" == *"will hide other files in $SB_PREFIX_MOUNT"*"aborted by user"* ]]
}

@test "install.sh stops before any change when it cannot look into the prefix" {
  _full_sandbox_env
  mkdir -p "$SB_PREFIX_MOUNT"; echo photo > "$SB_PREFIX_MOUNT/data"
  local mode
  for mode in 000 100 400; do   # closed, no list, no way in
    chmod "$mode" "$SB_PREFIX_MOUNT"
    run bash "$SB_ROOT/install.sh" --yes
    chmod 755 "$SB_PREFIX_MOUNT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot look into $SB_PREFIX_MOUNT"* ]]
    [ ! -e "$SANDBOX/sudo.log" ]
  done
}

@test "migrate proceeds when the PARENT is mounted but the prefix itself is not (normal DSM)" {
  _full_sandbox_env
  # Regression for the DSM reality: /home is itself a mount. A mounted parent must
  # NOT be treated as the old 'whole homes share' error — only a mount at the
  # prefix is. Here only dirname(prefix) is listed in /proc/mounts.
  mkdir -p "$SB_PREFIX_MOUNT/.linuxbrew/bin"
  printf '#!/bin/sh\necho brew\n' > "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
  chmod +x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
  printf 'vol %s ext4 rw 0 0\n' "$(dirname "$SB_PREFIX_MOUNT")" > "$SANDBOX/proc-mounts"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"state: foreign-backing"* ]]
  [ -x "$SB_PREFIX_STORE/.linuxbrew/bin/brew" ]   # migration proceeded, not refused
}

@test "migrate stops while a brew process runs" {
  _full_sandbox_env
  _old_prefix
  printf '#!/bin/sh\nexit 0\n' > "$SB_PGREP"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"a 'brew' process is running"* ]]
  [ ! -e "$SB_PREFIX_STORE" ]
}

@test "migrate stops when the copy fails or has no brew, and the next run finishes" {
  _full_sandbox_env
  _old_prefix
  cp "$SB_RSYNC" "$SANDBOX/rsync-ok"
  local end
  for end in 'exit 0' '"$0-ok" "$@"; exit 23'; do   # no copy at all, then a complete copy with an error
    printf '#!/bin/sh\n%s\n' "${end/\$0-ok/$SANDBOX/rsync-ok}" > "$SB_RSYNC"
    run bash "$SB_ROOT/install.sh" --yes
    [ "$status" -ne 0 ]
    [ -x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew" ]
    [ ! -e "$MOUNT_LOG" ]
  done
  SB_RSYNC="$SANDBOX/rsync-ok" run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(ls -A "$SB_PREFIX_STORE")" = .linuxbrew ]
}

@test "migrate keeps owners, modes and links, and mounts only after the copy" {
  _full_sandbox_env
  _old_prefix
  sed 's|^mkdir -p "$dst"$|echo "RSYNC $*" >> "$MOUNT_LOG"; &|' "$SB_RSYNC" > "$SANDBOX/rsync-log"; chmod +x "$SANDBOX/rsync-log"
  SB_RSYNC="$SANDBOX/rsync-log" run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(cut -d' ' -f1 "$MOUNT_LOG" | tr '\n' ' ')" = "RSYNC RSYNC MOUNT " ]
  [ "$(grep -c '^RSYNC -aH --numeric-ids --delete ' "$MOUNT_LOG")" = 2 ]
  [ "$(grep -c "^$SANDBOX/rsync-log " "$SANDBOX/sudo.log")" = 2 ]   # only root can read and keep the files of a service
}

@test "migrate stops before the copy while a program can write in the old prefix, and names it" {
  _full_sandbox_env
  _old_prefix
  local link
  for link in fd/5 cwd; do       # a file that is open for writing, or a database that works there
    _program 123 my-database "$link"
    run bash "$SB_ROOT/install.sh" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"my-database (process 123)"* ]]
    [ ! -e "$SB_PREFIX_STORE" ]
    [ -x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew" ]
    rm -r "$SB_PROC/123"
  done
}

@test "migrate asks through sudo which programs use the old prefix, because a service can have another user" {
  _full_sandbox_env
  _old_prefix
  _program 123 my-database cwd; mv "$SB_PROC/123" "$SANDBOX/123"
  sed "s|^exec |mv '$SANDBOX/123' '$SB_PROC/123' 2>/dev/null; &|" "$SB_SUDO" > "$SANDBOX/sudo2"; chmod +x "$SANDBOX/sudo2"
  SB_SUDO="$SANDBOX/sudo2" run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"my-database (process 123)"* ]]
  [ ! -e "$SB_PREFIX_STORE" ]
}

@test "migrate stops when it cannot see which programs use the old prefix" {
  _full_sandbox_env
  _old_prefix
  sed 's|^exec |[ "$1" = sh ] \&\& exit 1; &|' "$SB_SUDO" > "$SANDBOX/sudo2"; chmod +x "$SANDBOX/sudo2"
  mkdir "$SANDBOX/bin" "$SANDBOX/no-bin"; printf '#!/bin/sh\nexit 1\n' > "$SANDBOX/bin/find"; chmod +x "$SANDBOX/bin/find"
  local case
  for case in "$SANDBOX/sudo2 no-bin" "$SB_SUDO bin"; do   # sudo fails, then find fails
    PATH="$SANDBOX/${case#* }:$PATH" SB_SUDO="${case% *}" run bash "$SB_ROOT/install.sh" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot see which programs use"* ]]
    [ ! -e "$SB_PREFIX_STORE" ]
  done
}

@test "migrate goes on while programs only read or run from the old prefix" {
  [ -d /proc/self/fd ] || skip "needs /proc"
  _full_sandbox_env
  _old_prefix
  export SB_PROC=/proc
  local old="$SB_PREFIX_MOUNT/.linuxbrew" pid
  echo text > "$old/read"; mkfifo "$SANDBOX/fifo"; cp "$BASH" "$old/bin/fish"   # not sleep: on Ubuntu 26.04 it needs its own name
  ( cd /; exec "$old/bin/fish" -c 'read -r -t 60 <> "$0"' "$SANDBOX/fifo" 7< "$old/read" 3>&- ) & pid=$!
  run bash "$SB_ROOT/install.sh" --yes
  kill "$pid"
  [ "$status" -eq 0 ]
}

@test "migrate stops when a program starts to write during a copy, and the next run finishes" {
  _full_sandbox_env
  _old_prefix
  local pass
  for pass in 1 2; do
    _program 123 my-database cwd; mv "$SB_PROC/123" "$SANDBOX/123"; rm -f "$SANDBOX/passes"
    printf '#!/bin/sh\n"%s" "$@"; echo >> "%s/passes"\n[ $(wc -l < "%s/passes") != %s ] || mv "%s/123" "%s/123"\n' \
      "$SB_RSYNC" "$SANDBOX" "$SANDBOX" "$pass" "$SANDBOX" "$SB_PROC" > "$SANDBOX/rsync-slow"; chmod +x "$SANDBOX/rsync-slow"
    SB_RSYNC="$SANDBOX/rsync-slow" run bash "$SB_ROOT/install.sh" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"my-database (process 123)"* ]]
    [ -x "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew" ]
    [ ! -e "$MOUNT_LOG" ]
    rm -r "$SB_PROC/123"
  done
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(ls -A "$SB_PREFIX_STORE")" = .linuxbrew ]
}

@test "migrate also gets what changed during the copy" {
  _full_sandbox_env
  _old_prefix
  printf '#!/bin/sh\n"%s" "$@"\necho LATER > "%s"\n' "$SB_RSYNC" "$SB_PREFIX_MOUNT/.linuxbrew/later" > "$SANDBOX/rsync-slow"; chmod +x "$SANDBOX/rsync-slow"
  SB_RSYNC="$SANDBOX/rsync-slow" run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$SB_PREFIX_STORE/.linuxbrew/later")" = LATER ]
}

@test "migrate puts the copy on the disk before it renames the old prefix" {
  # Without sync, a power cut leaves empty files in the store, and the old prefix is already gone.
  _full_sandbox_env
  _old_prefix; mkdir "$SANDBOX/bin"
  printf '#!/bin/sh\n[ -d "%s" ] && [ -d "%s" ] && : > "%s"\n' "$SB_PREFIX_MOUNT/.linuxbrew" "$SB_PREFIX_STORE/.linuxbrew" "$SANDBOX/synced" > "$SANDBOX/bin/sync"; chmod +x "$SANDBOX/bin/sync"
  PATH="$SANDBOX/bin:$PATH" run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ -e "$SANDBOX/synced" ]
}

@test "migrate tells what to do when the mount fails, and does not offer to delete the old prefix" {
  _full_sandbox_env
  _old_prefix
  SB_MOUNT=false run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"Keep this session open"*"re-run install.sh"* ]]
  [[ "$output" != *"rm -rf"* ]]
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
}

@test "migrate refuses before the copy when .linuxbrew itself is a mount" {
  _full_sandbox_env
  _old_prefix
  echo "/dev/x $SB_PREFIX_MOUNT/.linuxbrew ext4 rw 0 0" > "$SB_PROC_MOUNTS"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"mounted at $SB_PREFIX_MOUNT/.linuxbrew;"* ]]
  [ ! -e "$SB_PREFIX_STORE" ]
}

@test "a dry run of the move uses no sudo and changes nothing, and it names a program that is in the way" {
  _full_sandbox_env
  _old_prefix
  local before; before="$(ls -lAR "$SB_PREFIX_MOUNT")"
  run bash "$SB_ROOT/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] $SB_SUDO mv $SB_PREFIX_MOUNT/.linuxbrew "* ]]
  _program 123 my-database cwd
  run bash "$SB_ROOT/install.sh" --dry-run
  [[ "$output" == *"my-database (process 123)"* ]]
  [ "$(ls -lAR "$SB_PREFIX_MOUNT")" = "$before" ]
  [ ! -e "$SB_PREFIX_STORE" ]
  [ ! -e "$SANDBOX/sudo.log" ]
}

@test "migrate renames the old prefix with sudo, because root can own the folder around it" {
  _full_sandbox_env
  _old_prefix
  sed "s|^exec |[ \"\$1\" = mv ] \&\& chmod 755 '$SB_PREFIX_MOUNT'; &|" "$SB_SUDO" > "$SANDBOX/sudo2"; chmod +x "$SANDBOX/sudo2"
  chmod 555 "$SB_PREFIX_MOUNT"
  SB_SUDO="$SANDBOX/sudo2" run bash "$SB_ROOT/install.sh" --yes
  chmod 755 "$SB_PREFIX_MOUNT"
  [ "$status" -eq 0 ]
  [ -d "$(compgen -G "$SB_PREFIX_MOUNT/.linuxbrew.synobrew-old-*")" ]
}

@test "migrate stops when it cannot rename the old prefix, and the next run finishes" {
  _full_sandbox_env
  _old_prefix
  sed 's|^exec |[ "$1" = mv ] \&\& exit 1; &|' "$SB_SUDO" > "$SANDBOX/sudo2"; chmod +x "$SANDBOX/sudo2"
  SB_SUDO="$SANDBOX/sudo2" run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot rename"* ]]
  [ ! -e "$MOUNT_LOG" ]
  echo LATER > "$SB_PREFIX_MOUNT/.linuxbrew/later"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$SB_PREFIX_STORE/.linuxbrew/later")" = LATER ]
  [ "$(ls -A "$SB_PREFIX_STORE")" = .linuxbrew ]
}

@test "persist_shellenv sets HOMEBREW_GIT_PATH when the system git is new enough" {
  _full_sandbox_env
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  grep -q "HOMEBREW_GIT_PATH=\"$SANDBOX/git-stub\"" "$SB_HOME/.profile"
}

@test "persist_shellenv warns and omits HOMEBREW_GIT_PATH when git is too old" {
  _full_sandbox_env
  printf '#!/bin/sh\necho "git version 2.6.0"\n' > "$SANDBOX/git-old"; chmod +x "$SANDBOX/git-old"
  export SB_GIT="$SANDBOX/git-old"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"older than Homebrew's 2.7.0"* ]]
  ! grep -q HOMEBREW_GIT_PATH "$SB_HOME/.profile"
}

@test "persist_shellenv warns and omits HOMEBREW_GIT_PATH when no system git is present" {
  _full_sandbox_env
  export SB_GIT="$SANDBOX/no-such-git"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"no system git found"* ]]
  ! grep -q HOMEBREW_GIT_PATH "$SB_HOME/.profile"
}

@test "persist_shellenv makes HOMEBREW_TEMP sticky + not world-writable (brew doctor clean)" {
  _full_sandbox_env
  umask 000                        # as on DSM
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ -d "$SB_HOME/tmp" ]
  local perms; perms="$(stat -c '%A' "$SB_HOME/tmp" 2>/dev/null || stat -f '%Sp' "$SB_HOME/tmp")"
  [[ "$perms" == *t ]]              # sticky bit set (e.g. drwxr-xr-t)
  [ "${perms:5:1}" != "w" ]        # group-write bit off
  [ "${perms:8:1}" != "w" ]        # other-write bit off (not world-writable)
}

@test "persist_shellenv keeps a private ~/tmp private" {
  _full_sandbox_env
  mkdir -m 700 "$SB_HOME/tmp"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$(ls -ld "$SB_HOME/tmp")" == drwx-----T* ]]
}

@test "persist_shellenv removes HOMEBREW_NO_SANDBOX_LINUX from an existing block (Homebrew 7 deprecated it)" {
  _full_sandbox_env
  export SHELL=/bin/sh SB_PARENT_COMM=fish
  local fish="$SB_HOME/.config/fish/conf.d/synobrew.fish"; mkdir -p "$(dirname "$fish")"
  printf '# synobrew start\nexport HOMEBREW_NO_SANDBOX_LINUX="1"\n# synobrew end\n' > "$SB_HOME/.profile"
  printf '# synobrew start\nset -gx HOMEBREW_NO_SANDBOX_LINUX "1"\n# synobrew end\n' > "$fish"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$SB_HOME/.profile" "$fish" | grep -c 'HOMEBREW_NO_SANDBOX_LINUX')" -eq 0 ]
}

@test "persist_shellenv wraps its lines in ONE removable # synobrew start/end block" {
  _full_sandbox_env
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  # the complete file: each line on its own, no per-line markers
  printf '%s\n' '# synobrew start' "eval \"\$($SB_PREFIX_MOUNT/.linuxbrew/bin/brew shellenv)\"" \
    "export HOMEBREW_TEMP=\"$SB_HOME/tmp\"" "export HOMEBREW_GIT_PATH=\"$SANDBOX/git-stub\"" \
    '# synobrew end' | cmp - "$SB_HOME/.profile"
}

@test "persist_shellenv preserves user rc content and collapses a legacy per-line entry into the block" {
  _full_sandbox_env
  # user content + an OLD-format synobrew entry (bare '# synobrew' + a managed line)
  printf 'export USER_THING=1\n# synobrew\nexport HOMEBREW_NO_SANDBOX_LINUX="1"\n' > "$SB_HOME/.profile"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  grep -q '^export USER_THING=1$' "$SB_HOME/.profile"                     # user content kept
  [ "$(grep -c '^# synobrew start$' "$SB_HOME/.profile")" -eq 1 ]         # exactly one block
  [ "$(grep -c '^# synobrew$' "$SB_HOME/.profile")" -eq 0 ]               # legacy bare marker gone
  [ "$(grep -c 'HOMEBREW_NO_SANDBOX_LINUX' "$SB_HOME/.profile")" -eq 0 ]  # its line gone too
}

@test "persist_shellenv leaves the block where it stands on a re-run" {
  _full_sandbox_env
  run bash "$SB_ROOT/install.sh" --yes
  # A shell from Homebrew needs the PATH that the block sets. Above the block, exec
  # does not find it, and the login ends.
  echo 'exec fish' >> "$SB_HOME/.profile"
  cp "$SB_HOME/.profile" "$SANDBOX/before"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  cmp "$SANDBOX/before" "$SB_HOME/.profile"
}

@test "persist_shellenv puts the block where the entries of an older version stood" {
  _full_sandbox_env
  # what those versions wrote for each line: an empty line, a bare marker, the line
  printf '\n# synobrew\n%s\n' "eval \"\$($SB_PREFIX_MOUNT/.linuxbrew/bin/brew shellenv)\"" \
    'export HOMEBREW_TEMP="/old/tmp"' 'export HOMEBREW_GIT_PATH="/old/git"' > "$SB_HOME/.profile"
  echo 'exec fish' >> "$SB_HOME/.profile"
  export SHELL=/bin/sh SB_PARENT_COMM=fish
  local fish="$SB_HOME/.config/fish/conf.d/synobrew.fish"; mkdir -p "$(dirname "$fish")"
  printf '\n# synobrew\n%s\n' "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew shellenv fish | source" \
    'set -gx HOMEBREW_TEMP "/old/tmp"' > "$fish"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(tail -n 1 "$SB_HOME/.profile")" = 'exec fish' ]
  [ "$(cat "$SB_HOME/.profile" "$fish" | grep -c '^# synobrew')" -eq 4 ]    # only start + end in each file
  [ "$(cat "$SB_HOME/.profile" "$fish" | grep -c '/old/')" -eq 0 ]          # the old values go too
}

@test "persist_shellenv keeps the user's own line below a bare # synobrew comment" {
  _full_sandbox_env
  # Old entries that the user edited, other Homebrew lines, and lines that look like markers.
  local brew="$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"
  printf '# synobrew\n%s\n' "eval \"\$($brew shellenv)\" && exec fish" "#eval \"\$($brew shellenv)\"" \
    'eval "$(brew shellenv)"' "#$brew shellenv fish | source" "$brew shellenv fish | source; exec fish" \
    'export HOMEBREW_TEMP="/big"; umask 022' '#export HOMEBREW_TEMP="/big"' \
    'export HOMEBREW_NO_ANALYTICS=1' 'unset HOMEBREW_NO_SANDBOX_LINUX' \
    '# synobrew notes' '# synobrew start of my settings' '# synobrew end of my settings' > "$SB_HOME/.profile"
  cp "$SB_HOME/.profile" "$SANDBOX/before"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  head -n 24 "$SB_HOME/.profile" | cmp "$SANDBOX/before" -
}

@test "persist_shellenv keeps the user's lines between old entries, below the block" {
  _full_sandbox_env
  # the alias needs brew, so the block must stand at the place of the first entry
  printf '%s\n' '' 'alias today="$(brew --prefix)/bin/gdate +%d"' '' > "$SANDBOX/mine"
  { printf '# synobrew\neval "$(%s shellenv)"\n' "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew"; cat "$SANDBOX/mine"
    printf '# synobrew\nexport HOMEBREW_GIT_PATH="/old/git"\n'; } > "$SB_HOME/.profile"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SB_HOME/.profile")" = '# synobrew start' ]
  sed '1,/^# synobrew end$/d' "$SB_HOME/.profile" | cmp "$SANDBOX/mine" -
}

@test "persist_shellenv keeps a brew line that the user added" {
  _full_sandbox_env
  # Homebrew's installer tells people to add this line themselves.
  printf '%s\nexec fish\n' "eval \"\$($SB_PREFIX_MOUNT/.linuxbrew/bin/brew shellenv)\"" > "$SB_HOME/.profile"
  cp "$SB_HOME/.profile" "$SANDBOX/before"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  head -n 2 "$SB_HOME/.profile" | cmp "$SANDBOX/before" -
}

@test "persist_shellenv keeps the lines below a start marker that has no end marker" {
  _full_sandbox_env
  # one above a complete block, one below it
  printf '# synobrew start\nexport USER_THING=1\n# synobrew start\n# synobrew end\n# synobrew start\nexport USER_THING=2\n' > "$SB_HOME/.profile"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(grep -c '^export USER_THING=' "$SB_HOME/.profile")" -eq 2 ]
  [ "$(grep -c '^# synobrew' "$SB_HOME/.profile")" -eq 2 ]    # one start + one end
}

@test "persist_shellenv keeps the lines above an end marker that has no start marker" {
  _full_sandbox_env
  printf '# synobrew start\n# synobrew end\nexport USER_THING=1\n# synobrew end\n' > "$SB_HOME/.profile"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(tail -n 1 "$SB_HOME/.profile")" = 'export USER_THING=1' ]
}

@test "persist_shellenv keeps the user's Homebrew line below a block with a stray marker above it" {
  _full_sandbox_env
  printf '# synobrew\n# synobrew start\n# synobrew end\nexport HOMEBREW_NO_ANALYTICS=1\n' > "$SB_HOME/.profile"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(tail -n 1 "$SB_HOME/.profile")" = 'export HOMEBREW_NO_ANALYTICS=1' ]
}

@test "persist_shellenv writes into a symlinked rc file" {
  _full_sandbox_env
  touch "$SB_HOME/dotprofile"; ln -s dotprofile "$SB_HOME/.profile"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ -L "$SB_HOME/.profile" ]
  grep -q 'brew shellenv' "$SB_HOME/dotprofile"
  [ "$(ls -A "$SB_HOME" | grep -c 'synobrew\.tmp')" -eq 0 ]    # no temporary copy left
}

@test "persist_shellenv keeps the mode of the rc file with any umask" {
  _full_sandbox_env
  export SHELL=/bin/sh SB_PARENT_COMM=fish
  touch "$SB_HOME/.profile"; chmod 664 "$SB_HOME/.profile"
  umask 077
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$(ls -l "$SB_HOME/.profile")" == -rw-rw-r--* ]]
  # the next file is new, so there the umask counts
  [[ "$(ls -l "$SB_HOME/.config/fish/conf.d/synobrew.fish")" == -rw-------* ]]
}

@test "persist_shellenv replaces the rc file in one step" {
  _full_sandbox_env
  echo 'export USER_THING=1' > "$SB_HOME/.profile"
  exec 4< "$SB_HOME/.profile"                       # a login that reads the file during the run
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(cat <&4)" = 'export USER_THING=1' ]          # it gets the complete old file
}

@test "persist_shellenv keeps the user's lines when awk hides a full disk" {
  _full_sandbox_env
  # On a full disk, BusyBox awk loses its output and still exits with 0. The file size
  # limit stands in for the full disk.
  mkdir "$SANDBOX/bin"
  printf '#!/bin/sh\ntrap "" XFSZ; ulimit -f 0; "%s" "$@"; exit 0\n' "$(command -v awk)" > "$SANDBOX/bin/awk"
  chmod +x "$SANDBOX/bin/awk"
  echo 'export USER_THING=1' > "$SB_HOME/.profile"
  PATH="$SANDBOX/bin:$PATH" run bash "$SB_ROOT/install.sh" --yes
  [ "$(head -n 1 "$SB_HOME/.profile")" = 'export USER_THING=1' ]
}

@test "persist_shellenv does not change the rc file when a step of the write fails" {
  _full_sandbox_env
  export SB_PREFIX_STORE="$SB_PREFIX_MOUNT"; mkdir -p "$SB_PREFIX_MOUNT"   # the mount stub needs cp
  mkdir "$SB_HOME/dots"; ln -s dots/profile "$SB_HOME/.profile"
  echo 'export USER_THING=1' > "$SB_HOME/dots/profile"
  local tool
  for tool in cp awk mv; do
    mkdir "$SANDBOX/$tool"                                       # a stub that notes its arguments and fails
    printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s"\nexit 1\n' "$SANDBOX/$tool/args" > "$SANDBOX/$tool/$tool"
    chmod +x "$SANDBOX/$tool/$tool"
    PATH="$SANDBOX/$tool:$PATH" run bash "$SB_ROOT/install.sh" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot write: $SB_HOME/.profile (not changed)"* ]]
    [ "$(cat "$SB_HOME/.profile")" = 'export USER_THING=1' ]
  done
  [ "$(grep -c 'dots/profile$' "$SANDBOX/awk/args")" -eq 1 ]     # one read, see _write_block
  [ "$(sed -n 1p "$SANDBOX/cp/args")" = "$(sed -n 3p "$SANDBOX/mv/args")" ]    # no "cp -p", see _write_block
  # The calls were "cp FILE COPY" and "mv -f COPY FILE". A rename is one step only inside one file
  # system. The two calls come from two runs, and each run must have a copy of its own.
  [ "$(dirname "$(sed -n 2p "$SANDBOX/mv/args")")" = "$(dirname "$(sed -n 3p "$SANDBOX/mv/args")")" ]
  [ "$(sed -n 2p "$SANDBOX/mv/args")" != "$(sed -n 2p "$SANDBOX/cp/args")" ]
}

@test "persist_shellenv does not change the rc file when it cannot build the block" {
  _full_sandbox_env
  printf '# synobrew start\n# synobrew end\n\nexport USER_THING=1\n' > "$SB_HOME/.profile"; cp "$SB_HOME/.profile" "$SANDBOX/before"
  printf() { [ "${2:-}" != '# synobrew start' ] && builtin printf "$@"; }; export -f printf
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  cmp "$SANDBOX/before" "$SB_HOME/.profile"
}

@test "persist_shellenv names each rc file that it cannot create, also when sh runs the script" {
  _full_sandbox_env
  export SHELL=/bin/sh SB_PARENT_COMM=fish
  local fish="$SB_HOME/.config/fish/conf.d/synobrew.fish"
  ln -s no-such-folder/profile "$SB_HOME/.profile"
  mkdir -p "$SB_HOME/.config/fish"; touch "$SB_HOME/.config/fish/conf.d"    # a file, not a folder
  run bash --posix "$SB_ROOT/install.sh" --yes      # as "sh install.sh" does where sh is bash
  [ "$status" -eq 1 ]
  [ "${lines[${#lines[@]}-1]}" = "synobrew: ERROR: cannot write: $SB_HOME/.profile $fish (not changed). Add the printed lines by hand." ]
  [[ "$output" == *"lines for $SB_HOME/.profile:"*"lines for $fish:"* ]]
}

@test "persist_shellenv does not change a read-only rc file, and still writes the others" {
  [ "$(id -u)" -ne 0 ] || skip "root can write to a read-only file"
  _full_sandbox_env
  export SHELL=/bin/sh SB_PARENT_COMM=fish
  echo 'export USER_THING=1' > "$SB_HOME/.profile"; chmod 400 "$SB_HOME/.profile"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot write: $SB_HOME/.profile (not changed)"* ]]
  [ "$(cat "$SB_HOME/.profile")" = 'export USER_THING=1' ]
  [ "$(ls -A "$SB_HOME" | grep -c 'synobrew\.tmp')" -eq 0 ]    # no temporary copy left
  grep -q 'shellenv fish' "$SB_HOME/.config/fish/conf.d/synobrew.fish"
}

@test "persist_shellenv prints the lines of the block, and a dry run writes nothing" {
  _full_sandbox_env
  run bash "$SB_ROOT/install.sh" --dry-run --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\n'"  export HOMEBREW_TEMP=\"$SB_HOME/tmp\""$'\n'* ]]    # a line of its own
  [ ! -e "$SB_HOME/.profile" ]
  run bash "$SB_ROOT/install.sh" --yes
  [[ "$output" == *$'\n'"  export HOMEBREW_TEMP=\"$SB_HOME/tmp\""$'\n'* ]]
}

@test "persist_shellenv also configures fish when it is the interactive shell (not \$SHELL)" {
  _full_sandbox_env
  export SHELL="/bin/sh"        # DSM login shell...
  export SB_PARENT_COMM="fish"  # ...but the user runs fish on top
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  # POSIX rc still written for the login shell (covers exec-fish-from-.profile):
  grep -q 'brew shellenv' "$SB_HOME/.profile"
  # AND the fish rc is written with fish-form lines:
  grep -q 'shellenv fish | source' "$SB_HOME/.config/fish/conf.d/synobrew.fish"
  grep -q "set -gx HOMEBREW_TEMP \"$SB_HOME/tmp\"" "$SB_HOME/.config/fish/conf.d/synobrew.fish"
  grep -q "set -gx HOMEBREW_GIT_PATH \"$SANDBOX/git-stub\"" "$SB_HOME/.config/fish/conf.d/synobrew.fish"
}

@test "persist_shellenv recognises a login shell (-fish) as the interactive shell" {
  _full_sandbox_env
  export SHELL=/bin/sh SB_PARENT_COMM=-fish
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [ -f "$SB_HOME/.config/fish/conf.d/synobrew.fish" ]
}

@test "persist_shellenv warns about old entries in config.fish and does not touch the file" {
  _full_sandbox_env
  export SB_PREFIX_STORE="$SB_PREFIX_MOUNT"; mkdir -p "$SB_PREFIX_MOUNT" "$SB_HOME/.config/fish"
  local line
  for line in "$SB_PREFIX_MOUNT/.linuxbrew/bin/brew shellenv fish | source" 'set -gx HOMEBREW_TEMP "/old"'; do
    printf '\n# synobrew\n%s\n' "$line" > "$SB_HOME/.config/fish/config.fish"
    cp "$SB_HOME/.config/fish/config.fish" "$SANDBOX/before"
    run bash "$SB_ROOT/install.sh" --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"config.fish has '# synobrew' entries"* ]]
    cmp "$SANDBOX/before" "$SB_HOME/.config/fish/config.fish"
  done
}

@test "persist_shellenv detects fish from an existing ~/.config/fish dir" {
  _full_sandbox_env
  export SHELL="/bin/sh"
  export SB_PARENT_COMM="sh"        # parent is not fish...
  mkdir -p "$SB_HOME/.config/fish"  # ...but a fish config dir already exists
  # lines of the user: one that unsets a variable, another variable, and one without a marker
  printf '# synobrew\n%s\n' 'set -e HOMEBREW_NO_SANDBOX_LINUX' 'set -gx HOMEBREW_NO_ANALYTICS 1' > "$SB_HOME/.config/fish/config.fish"
  echo 'set -gx HOMEBREW_TEMP "/big"' >> "$SB_HOME/.config/fish/config.fish"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  grep -q 'shellenv fish | source' "$SB_HOME/.config/fish/conf.d/synobrew.fish"
  [[ "$output" != *"older version"* ]]   # no old entries there, so no warning
}

@test "verify_and_summary prints DSM expected-warnings guidance, not a raw brew doctor wall" {
  _full_sandbox_env
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"EXPECTED on Synology"* ]]
  [[ "$output" == *"without sandboxing"* ]]
  [[ "$output" != *"HOMEBREW_NO_SANDBOX_LINUX"* ]]
  [[ "$output" == *"run 'brew doctor' yourself in a fresh shell"* ]]
}

@test "verify_and_summary suggests 'brew install gcc' on aarch64 (source builds)" {
  _full_sandbox_env
  export SB_UNAME_M="aarch64"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"brew install gcc"* ]]
}

@test "verify_and_summary does NOT nag about gcc on x86_64" {
  _full_sandbox_env
  export SB_UNAME_M="x86_64"
  run bash "$SB_ROOT/install.sh" --yes
  [ "$status" -eq 0 ]
  [[ "$output" != *"brew install gcc"* ]]
}

@test "foreign-prefix: warns and never migrates when brew exists at a non-standard prefix" {
  _full_sandbox_env
  # A real brew resolves via SB_BREW, but none at our mount -> foreign-prefix.
  printf '#!/bin/sh\necho brew\n' > "$SANDBOX/realbrew"; chmod +x "$SANDBOX/realbrew"
  export SB_BREW="$SANDBOX/realbrew"
  run bash "$SB_ROOT/install.sh" --dry-run --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"state: foreign-prefix"* ]]
  [[ "$output" == *"NOT safe to relocate"* ]]
  [[ "$output" != *"migrating existing prefix"* ]]   # must NOT take the migrate path
}
