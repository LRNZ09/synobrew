#!/usr/bin/env bats

load test_helper

setup() {
  SB_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  SANDBOX="$(mktemp -d)"
  # Fake DSM VERSION file and a fake libc that prints a glibc banner.
  mkdir -p "$SANDBOX/etc.defaults"
  printf 'productversion="7.2.1"\n' > "$SANDBOX/etc.defaults/VERSION"
  cat > "$SANDBOX/libc.so.6" <<'SH'
#!/bin/sh
echo "GNU C Library (GNU libc) stable release version 2.36."
SH
  chmod +x "$SANDBOX/libc.so.6"
  # A mount stub that just records its args (bind mount is impossible in CI).
  cat > "$SANDBOX/mount-stub" <<SH
#!/bin/sh
echo "MOUNT \$*" >> "$SANDBOX/mount.log"
SH
  chmod +x "$SANDBOX/mount-stub"
  export SB_PREFIX_MOUNT="$SANDBOX/home_linuxbrew"
  export SB_PREFIX_STORE="$SANDBOX/store"
  export SB_OWNER="$(id -un):$(id -gn)"
  export SB_LDD="$SANDBOX/ldd"
  export SB_OSRELEASE="$SANDBOX/os-release"
  export SB_LIBC="$SANDBOX/libc.so.6"
  export SB_DSM_VERSION_FILE="$SANDBOX/etc.defaults/VERSION"
  export SB_MOUNT="$SANDBOX/mount-stub"
}

teardown() { rm -rf "$SANDBOX"; }

@test "restore.sh --dry-run writes nothing" {
  run bash "$SB_ROOT/restore.sh" --dry-run
  [ "$status" -eq 0 ]
  [ ! -f "$SB_OSRELEASE" ]
  [ ! -f "$SB_LDD" ]
  [ ! -f "$SANDBOX/mount.log" ]
  [[ "$output" == *"[dry-run]"* ]]
}

@test "restore.sh writes ldd shim that reports glibc >= 2.13" {
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  [ -x "$SB_LDD" ]
  run "$SB_LDD" --version
  [[ "$output" == *"synobrew shim"* ]]
  [[ "$output" == *"2.36"* ]]
}

@test "restore.sh writes an ldd shim that Homebrew accepts when libc prints no version" {
  SB_LIBC="$SANDBOX/no-such-libc" bash "$SB_ROOT/restore.sh"
  source "$SB_ROOT/lib/common.sh"
  sb_version_ge "$(sb_parse_glibc "$("$SB_LDD" --version)")" 2.13
}

@test "restore.sh writes DSM-derived os-release" {
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  grep -q 'ID=synology' "$SB_OSRELEASE"
  grep -q 'PRETTY_NAME="Synology DSM 7.2.1"' "$SB_OSRELEASE"
}

@test "restore.sh calls mount with bind when not mounted" {
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  grep -q -- "-o bind" "$SANDBOX/mount.log"
}

@test "restore.sh does not re-mount when the store is already at the prefix (no duplicate mount)" {
  # Store already bind-mounted at the prefix == prefix and store are the same dir.
  export SB_PREFIX_STORE="$SANDBOX/store"
  mkdir -p "$SB_PREFIX_STORE"
  export SB_PREFIX_MOUNT="$SB_PREFIX_STORE"   # identical dev:inode -> already mounted
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already mounted"* ]]
  [ ! -f "$SANDBOX/mount.log" ]               # the mount stub was never invoked
}

@test "restore.sh does not write a shim that is up to date" {
  bash "$SB_ROOT/restore.sh"
  local before; before="$(ls -i "$SB_LDD" "$SB_OSRELEASE")"
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"up to date: $SB_LDD"*"up to date: $SB_OSRELEASE"* ]]
  [ "$(ls -i "$SB_LDD" "$SB_OSRELEASE")" = "$before" ]   # the same files, not new ones
}

@test "restore.sh refreshes an outdated shim and makes no backup of it" {
  printf "#!/bin/sh\n# synobrew ldd shim — an older version\necho old\n" > "$SB_LDD"; chmod +x "$SB_LDD"
  bash "$SB_ROOT/restore.sh"
  "$SB_LDD" --version | grep "synobrew shim) 2.36"
  printf "productversion=\"7.3\"\n" > "$SB_DSM_VERSION_FILE"; chmod 644 "$SB_LDD"   # a DSM update
  bash "$SB_ROOT/restore.sh"
  grep "PRETTY_NAME=\"Synology DSM 7.3\"" "$SB_OSRELEASE"
  [ -x "$SB_LDD" ]
  [ -z "$(ls "$SANDBOX" | grep "synobrew\.bak-")" ]
}

@test "restore.sh keeps an original ldd that prints a version, and makes no backup" {
  # A real ldd prints more lines below its version. Enough of them fill the pipe, so a
  # check that stops reading at the first match fails on each run, not only on some.
  printf '#!/bin/sh\necho "ldd (Ubuntu GLIBC 2.31-0ubuntu9) 2.31"\nexec seq 100000\n' > "$SB_LDD"
  chmod +x "$SB_LDD"
  local before; before="$(cksum < "$SB_LDD")"
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"keeping the original ldd"* ]]
  ! grep -q 'synobrew shim' "$SB_LDD"            # not overwritten with our shim
  [ "$(cksum < "$SB_LDD")" = "$before" ]         # byte-for-byte unchanged
  [ -z "$(compgen -G "$SB_LDD.synobrew.bak-*")" ]
}

@test "restore.sh backs up each original that it replaces, also a second one" {
  # An earlier original already has a backup. Then a DSM update puts new files there.
  # They only mention synobrew, which does not make them shims.
  local f
  for f in "$SB_LDD" "$SB_OSRELEASE"; do echo FIRST > "$f.synobrew.bak-100"; echo "# SECOND, not from synobrew" > "$f"; done
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  for f in "$SB_LDD" "$SB_OSRELEASE"; do
    grep -q '^# synobrew .* shim' "$f"
    [ "$(cat "$f".synobrew.bak-*)" = "$(printf 'FIRST\n# SECOND, not from synobrew')" ]
  done
  run bash "$SB_ROOT/restore.sh"                                # no backup of a shim
  [ "$(ls "$SANDBOX" | grep -c 'synobrew\.bak-')" -eq 4 ]
}

@test "restore.sh stops when a backup fails, and keeps only the original" {
  # As on a full disk: cp leaves a part of the copy. It must not look like a backup later.
  echo ORIGINAL > "$SB_OSRELEASE"; mkdir "$SANDBOX/bin"
  printf '#!/bin/sh\nfor last; do :; done; echo PART > "$last"; exit 1\n' > "$SANDBOX/bin/cp"; chmod +x "$SANDBOX/bin/cp"
  PATH="$SANDBOX/bin:$PATH" run bash "$SB_ROOT/restore.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot back up $SB_OSRELEASE"* ]]
  [ "$(cat "$SB_OSRELEASE"*)" = ORIGINAL ]
}

@test "restore.sh stops without the values from install.sh and mounts nothing" {
  # By hand with sudo, HOME is the home of root. An empty store there would hide a working Homebrew.
  local v
  for v in SB_PREFIX_STORE SB_OWNER; do
    HOME="$SANDBOX/root" run env -u "$v" bash "$SB_ROOT/restore.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$v"*"install.sh"* ]]
    [ ! -e "$SANDBOX/mount.log" ]
    [ ! -e "$SB_LDD" ]
  done
}

@test "restore.sh stops at an option that it does not know" {
  local args
  for args in --help '--verbose --dry-run' '--dry-run --verbose'; do
    run bash "$SB_ROOT/restore.sh" $args
    [ "$status" -ne 0 ]
    [[ "$output" == *"unknown argument"* ]]
    [ ! -e "$SANDBOX/mount.log" ]
    [ ! -e "$SB_LDD" ]
  done
}

@test "restore.sh replaces a symlink and leaves its target alone" {
  # os-release is a link on many systems. An ldd can be a link to a program with more names.
  printf 'ORIGINAL\n' > "$SANDBOX/lib-os-release"; ln -s lib-os-release "$SB_OSRELEASE"
  printf '#!/bin/sh\necho "applet not found"\n' > "$SANDBOX/multi"; chmod +x "$SANDBOX/multi"
  cp "$SANDBOX/multi" "$SANDBOX/multi.before"; ln -s multi "$SB_LDD"
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$SANDBOX/lib-os-release")" = ORIGINAL ]
  [ "$(cat "$SB_OSRELEASE".synobrew.bak-*)" = ORIGINAL ]
  cmp "$SANDBOX/multi.before" "$SANDBOX/multi"
  [ ! -L "$SB_OSRELEASE" ]; grep -q 'synobrew os-release shim' "$SB_OSRELEASE"
  [ ! -L "$SB_LDD" ]; grep -q 'synobrew ldd shim' "$SB_LDD"
}

@test "restore.sh gives the shims the same mode with any umask" {
  local mask
  for mask in 000 077; do
    rm -f "$SB_LDD" "$SB_OSRELEASE"
    ( umask "$mask"; bash "$SB_ROOT/restore.sh" )
    [ "$(ls -l "$SB_LDD" | cut -c1-10)" = -rwxr-xr-x ]
    [ "$(ls -l "$SB_OSRELEASE" | cut -c1-10)" = -rw-r--r-- ]
  done
}

@test "restore.sh stops when it cannot rename a shim into place, and the original stays" {
  echo ORIGINAL > "$SB_OSRELEASE"; touch "$SB_OSRELEASE.synobrew.bak-100"; mkdir "$SANDBOX/bin"
  printf '#!/bin/sh\n[ "$3" != "%s" ] && exec /bin/mv "$@"\nexit 1\n' "$SB_OSRELEASE" > "$SANDBOX/bin/mv"; chmod +x "$SANDBOX/bin/mv"
  PATH="$SANDBOX/bin:$PATH" run bash "$SB_ROOT/restore.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot write $SB_OSRELEASE"* ]]
  [ "$(cat "$SB_OSRELEASE")" = ORIGINAL ]
  [ -z "$(ls "$SANDBOX" | grep 'synobrew\.tmp\.')" ]
}

@test "restore.sh keeps the old shim complete when the disk is full" {
  # A size limit of 0 for files makes each write fail, as a full disk does.
  printf '# synobrew os-release shim\nold\n' > "$SB_OSRELEASE"; cp "$SB_OSRELEASE" "$SANDBOX/before"
  printf '#!/bin/sh\necho 2.36\n' > "$SB_LDD"; chmod +x "$SB_LDD"
  SB_MOUNT=true run bash -c 'trap "" XFSZ; ulimit -f 0; exec bash "$1"' _ "$SB_ROOT/restore.sh"
  [ "$status" -ne 0 ]
  cmp "$SANDBOX/before" "$SB_OSRELEASE"
  [ -z "$(ls "$SANDBOX" | grep 'synobrew\.tmp\.')" ]
}

@test "restore.sh backs up a link that leads nowhere" {
  ln -s no-such-file "$SB_OSRELEASE"
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  [ "$(readlink "$SB_OSRELEASE".synobrew.bak-*)" = no-such-file ]
}

@test "restore.sh repairs the mode of a shim, but not in a dry run" {
  bash "$SB_ROOT/restore.sh"; chmod 600 "$SB_OSRELEASE"
  bash "$SB_ROOT/restore.sh" --dry-run
  [ "$(ls -l "$SB_OSRELEASE" | cut -c1-10)" = -rw------- ]
  bash "$SB_ROOT/restore.sh"
  [ "$(ls -l "$SB_OSRELEASE" | cut -c1-10)" = -rw-r--r-- ]
}
