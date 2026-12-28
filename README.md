# Synobrew

`synobrew`[^liber] is a small, auditable installer for Homebrew (Linuxbrew) on Synology DSM 7.x —
a minimal alternative to heavier setups. It makes the few DSM-specific fixes
Homebrew needs, keeps them alive across reboots via a DSM boot task, and can
repair or migrate an existing install in place.

> **Unofficial / best-effort.** Homebrew does not officially support Synology.
> This runs privileged code on a data-bearing NAS — read the scripts first,
> snapshot/back up before running, and keep your NAS off the public internet.

## Requirements

- Synology NAS on **DSM 7.1+** (7.2+ recommended), **x86_64** (or aarch64 — see below).
- **User Home service** enabled: Control Panel → User & Group → Advanced → User Home.
- **SSH** enabled; log in as a **non-root** user in the `administrators` group (has sudo).
- **git** — install via Package Center (SynoCommunity) or `brew install git` afterward. If a system git ≥ 2.7.0 is present, synobrew points Homebrew at it automatically via `HOMEBREW_GIT_PATH` (Homebrew resets its own `PATH` and otherwise can't see `/usr/local/bin`).
- **Ruby is _not_ required.** Homebrew ships its own portable Ruby (an `arm64_linux`/`x86_64_linux` bottle) and installs it automatically on DSM 7.x. A SynoCommunity Ruby was only needed on Homebrew older than 4.5.0 (before official arm64-Linux portable-ruby), or on systems with glibc < 2.13 — neither applies to DSM 7.x (glibc ~2.36).

| `uname -m` | Support |
|------------|---------|
| `x86_64` / `amd64` | Supported (full bottles). |
| `aarch64` / `arm64` | Works, but Linux bottles are thin — many formulae build from source and can OOM on low-RAM units. |
| 32-bit (`armv7l`, `i686`, …) | Not supported — the installer refuses. |

## What it changes

- Bind-mounts **only** `/home/linuxbrew` from `~/.tools/synobrew/prefix` (never the whole homes share).
- Writes a `/usr/bin/ldd` shim (Homebrew probes glibc via `ldd`; DSM has none).
- Writes `/etc/os-release` (cosmetic — silences a per-command warning).
- Registers a **DSM boot task** that runs a one-line `mount` command held in DSM's own root-only config (nothing is installed under your home for the root boot task to run).
- Persists shell env — it detects your **interactive** shell (including fish, which `$SHELL` misreports on DSM) and writes: the `brew shellenv` line, `HOMEBREW_TEMP` (keeps big temp writes off DSM's small system partition; created with mode `1755` or stricter), and `HOMEBREW_GIT_PATH` when a suitable system git is found. POSIX shells get these as a single `# synobrew start`…`# synobrew end` block in `~/.profile` (or `~/.zshrc`, or `~/.bash_profile` when that file hides `~/.profile` from bash) — trivial to remove by hand; **fish** gets a self-contained drop-in at `~/.config/fish/conf.d/synobrew.fish`, which fish auto-sources _before_ your `config.fish` (so brew is ready before your interactive commands) and never touches `config.fish`. A re-run replaces the block where it stands and keeps every line of yours outside it. To override a value, set it again below the block (fish: in `config.fish`), not inside it.
- An original `/usr/bin/ldd` or `/etc/os-release` is backed up as `<path>.synobrew.bak-<epoch>` just before synobrew replaces it. An `ldd` that prints a version stays as it is.
- On a **fresh** install (only when Homebrew isn't already present), it downloads and runs Homebrew's official installer via `curl | bash` from `raw.githubusercontent.com/Homebrew/install/HEAD` — this is inherent to Homebrew, not synobrew-specific. That revision is unpinned (`HEAD`); set `SB_BREW_INSTALL_URL` to a specific commit/tag to pin or audit it, and use `--dry-run` to see the action without running it.

## Install

```sh
git clone https://github.com/<you>/synobrew.git
cd synobrew
less install.sh restore.sh lib/common.sh   # review before running
./install.sh                                # add --dry-run to preview, --yes for non-interactive
```

## Make it survive reboots (one manual step)

The bind mount is runtime-only. After install, register the boot task with the
**exact command the installer prints** (a one-line bind mount — no script file):

1. DSM → Control Panel → **Task Scheduler** → Create → **Triggered Task** → User-defined script.
2. **User:** `root`. **Event:** `Boot-up`.
3. **Run command:** paste the printed line, e.g.
   `mkdir -p /home/linuxbrew && mount -o bind '/volume1/homes/<you>/.tools/synobrew/prefix' /home/linuxbrew`

The command lives in DSM's root-only config, so no file under your home runs as
root at boot. It only re-creates the bind mount.

## After reboots vs after DSM updates

- **Reboot:** the boot task re-creates the mount automatically (the `ldd`/`os-release` shims persist across reboots).
  If Homebrew is gone after a reboot, look at the command in the task. It must start with
  `mkdir`. Older versions of synobrew printed `synobrew:` in front of it, and that fails.
- **DSM update:** a major update can wipe `/etc`, `/usr/bin`, and even the Task
  Scheduler entry. If Homebrew looks broken after an update, just re-run
  `./install.sh` — it is idempotent and repairs whatever is missing.

## Expected warnings on Synology (not errors)

Your first `brew` commands print `brew doctor`-style warnings that look alarming
but are **normal on DSM** — none of them means the install failed:

- **"Tier 2" / "your system glibc … is too old"** — DSM ships an old glibc, so Homebrew installs its _own_ glibc (a bottle download). Inherent to the platform, not synobrew. (arm64 Linux is Tier 2, or Tier 1 since Homebrew 5.0.)
- **"Sandbox unavailable: … without sandboxing"**, and in `brew doctor` **"Landlock is not supported by this Linux kernel"** — Homebrew 7 isolates its unpack, build and test steps with Landlock, which came with Linux 5.13. DSM kernels are older. Homebrew prints the warning and continues without the isolation; installed software is not affected. Ignore the advice to upgrade the kernel: it comes with DSM. Older versions of synobrew set `HOMEBREW_NO_SANDBOX_LINUX=1` to hide it. Homebrew 7 deprecated that variable. By Homebrew's own rules, `brew install` stops with an error from the next minor or major release if it is set. Re-run `./install.sh` once: it removes the line from the shell files that it names. Delete the line by hand from your other shell files, then log out and log in again.
- **"Git could not be found" / PATH / "bin not found" / "tools at both paths"** — install-time artifacts. `brew` resets its own `PATH` and can't see `/usr/local/bin`; synobrew fixes git via `HOMEBREW_GIT_PATH`, and the PATH notes clear as soon as you open a new shell that sources your rc.
- **"No developer tools installed"** — advisory, and it **persists even after `brew install gcc`**: the check looks for a _system_ compiler in `/usr/bin`, which DSM doesn't ship. Bottle installs need no compiler at all; for the source builds common on aarch64, `brew install gcc` (itself a bottle) gives Homebrew its own compiler. So install gcc to _build_, but don't expect this warning to disappear.

For the real check, run `brew doctor` yourself **in a fresh shell**.

## Repair & migration

`install.sh` is **install-or-repair**. Re-running it detects the current state:

- **Already synobrew-managed** → re-applies the shims, the mount and the shellenv where they are missing or outdated.
- **Prefix backed elsewhere** (e.g. an older whole-homes-share mount, or a plain
  directory) → **migrates** the data into `~/.tools/synobrew/prefix` and re-points
  the mount. Safe because the logical prefix `/home/linuxbrew/.linuxbrew` never
  changes. **Snapshot first**; the old copy is left aside, never deleted.
  Stop your services first. The move stops when it finds a program that can still write in
  the old copy, for example a database, and names it. It cannot see a program that opens
  its file only for a moment. After a move that stopped or failed, run `./install.sh` again.
- **Another disk, share or a damaged Homebrew at the prefix** → stops before any change and
  tells you what to do, because the mount of synobrew would hide it. For other files in that
  folder, you get a warning before the question to proceed.
- **Your login ends at once after a re-run of an older version** → a line such as `exec fish`
  stands above the synobrew block, where `fish` is not on the `PATH` yet. An update does not move
  that line. Connect with `ssh -t <you>@<nas> sh`, which does not read `~/.profile`. Move the
  line below `# synobrew end`, then log in again.
- **Homebrew at a different prefix** → left untouched (bottles are path-specific);
  the installer offers a fresh standard-prefix install alongside it.

## Uninstall (manual, conservative)

```sh
# 1. Homebrew's own uninstaller (as your user):
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/uninstall.sh)"
# 2. Remove synobrew's shims. These lines delete a file only if synobrew wrote it:
sudo grep -qs '^# synobrew .* shim' /usr/bin/ldd && sudo rm /usr/bin/ldd
sudo grep -qs '^# synobrew .* shim' /etc/os-release && sudo rm /etc/os-release
#    An original that synobrew replaced has a backup beside it, <path>.synobrew.bak-<epoch>.
#    Only if <path> is gone now, move the newest one back: sudo mv -n <backup> <path>
# 3. Unmount and remove the mount point (only if empty / you created it):
sudo umount /home/linuxbrew && sudo rmdir /home/linuxbrew 2>/dev/null || true
# 4. Delete the Boot-up task in Task Scheduler. Homebrew's uninstaller can leave your data in
#    the prefix store, for example a database in ~/.tools/synobrew/prefix/.linuxbrew/var.
#    Copy what you need, then remove the store:
rm -rf ~/.tools/synobrew
# 5. Remove synobrew's shell env. For fish: rm ~/.config/fish/conf.d/synobrew.fish
#    For POSIX shells: delete the block between `# synobrew start` and
#    `# synobrew end` (inclusive) in each of these files that has it: ~/.profile,
#    ~/.bash_profile, ~/.zshrc.
```

## Safety

`set -euo pipefail`; runs as a non-root user with ordinary `sudo` (no `NOPASSWD`
fragment); idempotent; `--dry-run` previews every privileged action; an original system
file is backed up before synobrew replaces it. Prefer **clone → read → run** over piping into a shell.

## Development

```sh
shellcheck install.sh restore.sh lib/common.sh
bats tests/
```

## Secret scanning

- Pre-commit hook (`.githooks/pre-commit`) runs `gitleaks` on staged changes.
  Enable per clone: `git config core.hooksPath .githooks` (needs `gitleaks`).
- CI (`.github/workflows/gitleaks.yml`) scans every push and PR.

## License

MIT — see [LICENSE](LICENSE).

[^liber]: Had it wanted a mythological patron, the obvious pick was **Liber** —
    the Roman god of brewing and fermentation, whose name also happens to mean
    *free*. A fitting one for a free thing that brews.
