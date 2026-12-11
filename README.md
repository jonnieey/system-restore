# system-restore

Idempotent, declarative "system restore" for an Arch Linux setup (packages + tools + dotfiles + selected system state). It is designed to reproduce this machine's user-facing setup on a fresh Arch install as accurately as practical, without cloning the full disk.

> **Platform:** Arch Linux (pacman/yay). User-level tooling via `uv`, `npm`, `cargo`, `go`, and `flatpak`.
> **Not a disk image.** This restores declared packages/config/state; it does not manage secrets or provision hardware from scratch.

## Files

- `system-restore.sh` — canonical entrypoint
- `system-restore.conf` — base/portable config (bash-sourced declarative data)
- `system-restore.machine.conf` — machine/hardware-specific overlay (optional)
- `Dockerfile`, `docker-compose.yml` — dry-run smoke test only

## Quick start

```bash
# Inspect what would happen (no changes)
./system-restore.sh --dry-run

# Run the full restore (on an Arch system, as a normal user)
./system-restore.sh

# Base-only (skip machine-specific overlay)
./system-restore.sh --skip machine

# Run selected steps
./system-restore.sh --only dotfiles,stow
./system-restore.sh --skip services,mirrors
```

## CLI

```text
./system-restore.sh [options]

Options:
  -n, --dry-run            Print actions without changing the system
  -c, --config <file>      Use a specific base config file
      --machine-config <f> Use a specific machine config file
      --only <steps>       Run only listed steps (comma-separated)
      --skip <steps>       Skip listed steps (comma-separated)
      --list-steps         Print available steps and exit
      --capture [file]     Export current machine state as config (stdout or file)
  -h, --help               Show help
```

### Steps (default order)

1. `preflight` — load/validate config
2. `sudo` — root guard + sudo keepalive (no-op in dry-run)
3. `mirrors` — optional reflector mirror refresh (runs before pacman)
4. `pacman` — `pacman -Syu --needed` for configured packages
5. `yay` — bootstrap yay if missing
6. `aur` — install AUR packages via yay
7. `uv` — install uv if missing
8. `uv_tools` — install uv tools (names or URL+command pairs)
9. `npm` — install global npm packages
10. `cargo` — install cargo tools (best-effort)
11. `go` — install go tools (best-effort)
12. `flatpak` — add Flathub if needed, install apps
13. `dotfiles` — clone/pull dotfiles repo
14. `build` — build-from-source pairs (local path or git URL)
15. `stow` — apply dotfiles with stow (`-D` then stow when `STOW_RESTOW=1`)
16. `settings` — locale/timezone/keymap (empty = no-op)
17. `groups_shell` — user groups + login shell
18. `services` — enable system/user systemd units (idempotent)
19. `summary` — report status/errors

`machine` may be used with `--skip` to prevent loading the machine overlay.

## Config schema

Configs are bash-sourced as **declarative data** (no side effects).

### Base (`system-restore.conf`)

Key variables:

- `DOTFILES_REPO`, `DOTFILES_BRANCH`, `DOTFILES_DIR`, `STOW_TARGET`, `STOW_RESTOW`
- `PACMAN_INSTALL_FLAGS`, `ERROR_LOG`
- `PACMAN_PACKAGES`, `AUR_PACKAGES` (also accepts legacy `YAY_PACKAGES`)
- `UV_TOOLS` (name or `"https://..." "uv tool install ."` pairs; URL may include `#branch`/`#tag`)
- `NPM_PACKAGES`, `CARGO_TOOLS`, `GO_TOOLS`, `FLATPAK_APPS`
- `BUILD_SOURCE_PAIRS` (`"path-or-url" "command"` pairs; for git URLs you can append `#branch`/`#tag`, e.g. `https://github.com/user/repo.git#mybranch`)
- `SYSTEMD_SYSTEM_ENABLE`, `SYSTEMD_USER_ENABLE`
- `USER_GROUPS`, `LOGIN_SHELL`
- `LOCALE`, `TIMEZONE`, `KEYMAP` (empty = no-op)
- `REFLECTOR_ENABLE`, `REFLECTOR_ARGS`
- `MACHINE_CONFIG`

### Machine overlay (`system-restore.machine.conf`)

Optional file for hardware/machine-tied items:

- `MACHINE_PACMAN_PACKAGES`, `MACHINE_AUR_PACKAGES`
- `MACHINE_SYSTEMD_SYSTEM_ENABLE`, `MACHINE_SYSTEMD_USER_ENABLE`
- `MACHINE_USER_GROUPS`
- `MACHINE_UV_TOOLS`, `MACHINE_NPM_PACKAGES`, `MACHINE_CARGO_TOOLS`, `MACHINE_GO_TOOLS`, `MACHINE_FLATPAK_APPS`
- `MACHINE_BUILD_SOURCE_PAIRS`

The script auto-loads `./system-restore.machine.conf` (repo-local) when present, or `MACHINE_CONFIG` if set.

## Capture / reconcile workflow

To regenerate config from the current machine:

```bash
# Print base config to stdout (also writes machine config when writing to a file)
./system-restore.sh --capture

# Write base + machine config files
./system-restore.sh --capture system-restore.conf
# => writes system-restore.conf and system-restore.machine.conf
```

Capture is read-only. It collects:

- pacman native/AUR packages (`pacman -Qqen` / `pacman -Qqem`)
- uv tools (`uv tool list`)
- npm globals (`npm ls -g --depth=0 --json`)
- cargo tools (`cargo install --list`)
- go tools (`~/go/bin` + `go version -m`)
- flatpak apps (`flatpak list --app`)
- enabled system/user systemd units
- groups, shell, locale, timezone, keymap

Reconciliation notes (apply after capture as needed):

- Sort/dedup and review diffs.
- Prefer uv/go over AUR for known dupes (`beancount` => uv, `yup` => go; `yup-git` removed).
- Keep machine-specific items in `system-restore.machine.conf`.
- Keep dotfiles URL/branch and build-from-source local paths as intentional manual config.

## Safety notes

- **Do not run as root.** The script exits if run as root; it uses `sudo` internally.
- **Dry-run first:** `./system-restore.sh --dry-run`.
- **No secrets:** SSH/GPG keys, tokens, passwords, and credential stores are intentionally not managed.
- **Pacman:** uses `pacman -Syu --needed` (no partial upgrades).
- **Stow conflicts:** conflicts are reported; resolve them and re-run `--only stow`.
- **Services/groups:** enabling services has side effects; group membership applies on next login.
- **Review machine overlay:** kernel/bootloader/drivers/VM/SDK packages are machine-specific by design.

## Docker smoke test

Docker validates script wiring/parsing/flow only (not a real restore).

```bash
docker compose build
docker compose run --rm system-restore
```

The default container command runs:

```bash
./system-restore.sh --dry-run --skip mirrors,services,groups_shell,settings,stow,build
```

This confirms argument parsing, config loading, step selection, and command rendering without making system changes.
