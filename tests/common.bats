#!/usr/bin/env bats

load test_helper

setup() { load_common; }

@test "sb_classify_arch: x86_64 is supported" {
  run sb_classify_arch x86_64
  [ "$status" -eq 0 ]
  [ "$output" = "supported" ]
}

@test "sb_classify_arch: aarch64 warns" {
  run sb_classify_arch aarch64
  [ "$output" = "warn" ]
}

@test "sb_classify_arch: armv7l is blocked" {
  run sb_classify_arch armv7l
  [ "$output" = "blocked" ]
}

@test "sb_classify_arch: empty is blocked" {
  run sb_classify_arch ""
  [ "$output" = "blocked" ]
}

@test "sb_version_ge: equal versions" {
  run sb_version_ge 2.36 2.36
  [ "$status" -eq 0 ]
}

@test "sb_version_ge: higher is >=" {
  run sb_version_ge 2.36 2.13
  [ "$status" -eq 0 ]
}

@test "sb_version_ge: lower is not >=" {
  run sb_version_ge 2.12 2.13
  [ "$status" -ne 0 ]
}

@test "sb_dsm_tier: 7.2 ok" {
  run sb_dsm_tier 7 2
  [ "$output" = "ok" ]
}

@test "sb_dsm_tier: 7.1 warn" {
  run sb_dsm_tier 7 1
  [ "$output" = "warn" ]
}

@test "sb_dsm_tier: 7.0 blocked" {
  run sb_dsm_tier 7 0
  [ "$output" = "blocked" ]
}

@test "sb_dsm_tier: 6.x blocked" {
  run sb_dsm_tier 6 2
  [ "$output" = "blocked" ]
}

@test "sb_dsm_tier: 8.x ok" {
  run sb_dsm_tier 8 0
  [ "$output" = "ok" ]
}

@test "sb_parse_glibc: extracts from banner" {
  run sb_parse_glibc "GNU C Library (GNU libc) stable release version 2.36."
  [ "$output" = "2.36" ]
}

@test "sb_parse_glibc: empty when absent" {
  run sb_parse_glibc "no version here"
  [ "$output" = "" ]
}

@test "sb_shell_from_path: fish" {
  run sb_shell_from_path /opt/homebrew/bin/fish
  [ "$output" = "fish" ]
}

@test "sb_shell_from_path: bash" {
  run sb_shell_from_path /bin/bash
  [ "$output" = "bash" ]
}

@test "sb_shell_from_path: zsh" {
  run sb_shell_from_path /bin/zsh
  [ "$output" = zsh ]
}

@test "sb_shell_from_path: unknown" {
  run sb_shell_from_path /usr/bin/nu
  [ "$output" = "other" ]
}

@test "sb_rc_file: fish -> conf.d drop-in (sourced before config.fish)" {
  run sb_rc_file fish /home/bob
  [ "$output" = "/home/bob/.config/fish/conf.d/synobrew.fish" ]
}

@test "sb_rc_file: zsh -> .zshrc" {
  run sb_rc_file zsh /home/bob
  [ "$output" = "/home/bob/.zshrc" ]
}

@test "sb_rc_file: bash -> .profile" {
  run sb_rc_file bash /home/bob
  [ "$output" = "/home/bob/.profile" ]
}

@test "sb_rc_file: bash -> .bash_profile when it hides .profile" {
  printf '# moved here from ~/.profile\nexport EDITOR=vi   # was in ~/.profile\nalias edit="vi ~/.bash_profile"\n' > "$BATS_TEST_TMPDIR/.bash_profile"
  run sb_rc_file bash "$BATS_TEST_TMPDIR"
  [ "$output" = "$BATS_TEST_TMPDIR/.bash_profile" ]
  : > "$BATS_TEST_TMPDIR/.bash_profile"     # an empty file hides .profile too
  run sb_rc_file bash "$BATS_TEST_TMPDIR"
  [ "$output" = "$BATS_TEST_TMPDIR/.bash_profile" ]
}

@test "sb_rc_file: sh -> .profile, also next to a .bash_profile" {
  touch "$BATS_TEST_TMPDIR/.bash_profile"
  run sb_rc_file sh "$BATS_TEST_TMPDIR"
  [ "$output" = "$BATS_TEST_TMPDIR/.profile" ]
}

@test "sb_rc_file: bash -> .profile when .bash_profile reads it" {
  echo '. ~/.profile' > "$BATS_TEST_TMPDIR/.bash_profile"
  run sb_rc_file bash "$BATS_TEST_TMPDIR"
  [ "$output" = "$BATS_TEST_TMPDIR/.profile" ]
}

@test "sb_shellenv_line: fish form" {
  run sb_shellenv_line fish /home/linuxbrew/.linuxbrew/bin/brew
  [ "$output" = "/home/linuxbrew/.linuxbrew/bin/brew shellenv fish | source" ]
}

@test "sb_shellenv_line: bash form" {
  run sb_shellenv_line bash /home/linuxbrew/.linuxbrew/bin/brew
  [ "$output" = 'eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"' ]
}

@test "sb_env_line: fish form uses set -gx" {
  run sb_env_line fish HOMEBREW_GIT_PATH /usr/local/bin/git
  [ "$output" = 'set -gx HOMEBREW_GIT_PATH "/usr/local/bin/git"' ]
}

@test "sb_env_line: posix form uses export" {
  run sb_env_line bash HOMEBREW_TEMP /home/bob/tmp
  [ "$output" = 'export HOMEBREW_TEMP="/home/bob/tmp"' ]
}

@test "sb_bak_name" {
  run sb_bak_name /etc/os-release 1720000000
  [ "$output" = "/etc/os-release.synobrew.bak-1720000000" ]
}

@test "sb_classify_state: managed (brew at std prefix + store mounted there)" {
  run sb_classify_state 1 1 0
  [ "$output" = "managed" ]
}

@test "sb_classify_state: foreign-backing (brew at std prefix but store not mounted there)" {
  run sb_classify_state 1 0 0
  [ "$output" = "foreign-backing" ]
}

@test "sb_classify_state: foreign-prefix" {
  run sb_classify_state 0 0 1
  [ "$output" = "foreign-prefix" ]
}

@test "sb_classify_state: fresh" {
  run sb_classify_state 0 0 0
  [ "$output" = "fresh" ]
}

@test "sb_dev_inode: returns dev:inode for existing path" {
  run sb_dev_inode "$SB_ROOT/lib/common.sh"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[0-9]+:[0-9]+$ ]]
}

@test "sb_dev_inode: empty for missing path" {
  run sb_dev_inode /no/such/path/xyz
  [ "$output" = "" ]
}

@test "sb_is_mounted: true when path is a mount point in the mounts file" {
  printf 'dev / ext4 rw 0 0\nsrc /home/linuxbrew ext4 rw 0 0\n' > "$BATS_TEST_TMPDIR/mounts"
  run sb_is_mounted /home/linuxbrew "$BATS_TEST_TMPDIR/mounts"
  [ "$status" -eq 0 ]
}

@test "sb_is_mounted: false when path is not a mount point" {
  printf 'dev / ext4 rw 0 0\n' > "$BATS_TEST_TMPDIR/mounts"
  run sb_is_mounted /home/linuxbrew "$BATS_TEST_TMPDIR/mounts"
  [ "$status" -ne 0 ]
}

@test "sb_is_mounted: false when only a folder inside or next to the path is a mount point" {
  local f; f="$(mktemp)"
  printf '/dev/a /home/linuxbrew/data ext4 rw 0 0\n/dev/b /home/linuxbrew2 ext4 rw 0 0\n' > "$f"
  run sb_is_mounted /home/linuxbrew "$f"
  rm -f "$f"
  [ "$status" -ne 0 ]
}

@test "sb_is_mounted: false (safe) when the mounts file is unreadable" {
  run sb_is_mounted /home/linuxbrew /no/such/mounts-file
  [ "$status" -ne 0 ]
}
