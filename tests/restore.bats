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

@test "restore.sh is idempotent (second run keeps the shim)" {
  bash "$SB_ROOT/restore.sh"
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ldd shim already present"* ]]
}

@test "restore.sh keeps a pre-existing non-synobrew ldd (does not clobber a real ldd)" {
  # A real ldd prints more lines below its version. Enough of them fill the pipe, so a
  # check that stops reading at the first match fails on each run, not only on some.
  printf '#!/bin/sh\necho "ldd (Ubuntu GLIBC 2.31-0ubuntu9) 2.31"\nexec seq 100000\n' > "$SB_LDD"
  chmod +x "$SB_LDD"
  local before; before="$(cksum < "$SB_LDD")"
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"keeping existing non-synobrew ldd"* ]]
  ! grep -q 'synobrew shim' "$SB_LDD"            # not overwritten with our shim
  [ "$(cksum < "$SB_LDD")" = "$before" ]         # byte-for-byte unchanged
}

@test "restore.sh backs up a foreign os-release only once (no per-boot accumulation)" {
  printf 'FOREIGN\n' > "$SB_OSRELEASE"
  printf 'FOREIGN\n' > "${SB_OSRELEASE}.synobrew.bak-100"   # a pre-existing (old-epoch) backup
  run bash "$SB_ROOT/restore.sh"
  [ "$status" -eq 0 ]
  # the had_bak guard must see the old backup and NOT create a second one
  [ "$(compgen -G "${SB_OSRELEASE}.synobrew.bak-*" | wc -l | tr -d ' ')" -eq 1 ]
  grep -q 'synobrew os-release shim' "$SB_OSRELEASE"        # shim written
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

@test "restore.sh stops and changes nothing when it cannot write a system file" {
  mkdir "$SANDBOX/etc"; export SB_OSRELEASE="$SANDBOX/etc/os-release"
  printf 'ORIGINAL\n' > "$SB_OSRELEASE"; chmod 555 "$SANDBOX/etc"
  run bash "$SB_ROOT/restore.sh"
  chmod 755 "$SANDBOX/etc"
  [ "$status" -ne 0 ]
  [ "$(cat "$SB_OSRELEASE")" = ORIGINAL ]
}
