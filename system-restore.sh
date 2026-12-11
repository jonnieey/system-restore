#!/usr/bin/env bash
set -u
set -o pipefail

# ----------------------------------------------------------------------
# Defaults (overridable by config / CLI)
# ----------------------------------------------------------------------
DRY_RUN=0
CONFIG_FILE=""
MACHINE_CONFIG_FILE=""
CAPTURE_OUT=""
DO_LIST_STEPS=0
DO_HELP=0
ONLY_STEPS=""
SKIP_STEPS=""
LOAD_MACHINE_CONFIG=1

DOTFILES_REPO="https://github.com/jonnieey/dotfiles.git"
DOTFILES_BRANCH=""
DOTFILES_DIR="$HOME/.dotfiles"
STOW_TARGET="$HOME"
STOW_RESTOW=1

PACMAN_INSTALL_FLAGS="--needed"
ERROR_LOG="$HOME/setup_errors.log"

PACMAN_PACKAGES=()
AUR_PACKAGES=()
YAY_PACKAGES=()
UV_TOOLS=()
NPM_PACKAGES=()
CARGO_TOOLS=()
GO_TOOLS=()
FLATPAK_APPS=()
BUILD_SOURCE_PAIRS=()

SYSTEMD_SYSTEM_ENABLE=()
SYSTEMD_USER_ENABLE=()
USER_GROUPS=()
LOGIN_SHELL=""

LOCALE=""
TIMEZONE=""
KEYMAP=""

REFLECTOR_ENABLE=0
REFLECTOR_ARGS="--latest 10 --protocol https --sort rate --save /etc/pacman.d/mirrorlist"

MACHINE_CONFIG=""
MACHINE_PACMAN_PACKAGES=()
MACHINE_AUR_PACKAGES=()
MACHINE_SYSTEMD_SYSTEM_ENABLE=()
MACHINE_SYSTEMD_USER_ENABLE=()
MACHINE_USER_GROUPS=()
MACHINE_BUILD_SOURCE_PAIRS=()
MACHINE_UV_TOOLS=()
MACHINE_NPM_PACKAGES=()
MACHINE_CARGO_TOOLS=()
MACHINE_GO_TOOLS=()
MACHINE_FLATPAK_APPS=()

ALL_STEPS=(preflight sudo mirrors pacman yay aur uv uv_tools npm cargo go flatpak dotfiles build stow settings groups_shell services summary)

# ----------------------------------------------------------------------
# Output / logging
# ----------------------------------------------------------------------
print_section() { printf '\n==> %s\n' "$1"; }
log_info() { printf '%s\n' "$*"; }
log_warn() { printf 'WARN: %s\n' "$*" >&2; }
log_error() {
    if (( DRY_RUN )); then
        printf 'ERROR: %s\n' "$*" >&2
    else
        printf 'ERROR: %s\n' "$*" | tee -a "$ERROR_LOG" >&2
    fi
}

command_exists() { command -v "$1" >/dev/null 2>&1; }
is_url() { [[ "$1" =~ ^https?:// ]]; }

die() {
    log_error "$*"
    exit 1
}

usage() {
    cat <<'EOF'
Usage: ./system-restore.sh [options]

Options:
  -n, --dry-run            Print actions without changing the system
  -c, --config <file>      Use a specific base config file
      --machine-config <f> Use a specific machine config file
      --only <steps>       Run only listed steps (comma-separated)
      --skip <steps>       Skip listed steps (comma-separated)
      --list-steps         Print available steps and exit
      --capture [file]     Export current machine state as config (stdout or file)
  -h, --help               Show help

Steps:
  preflight sudo mirrors pacman yay aur uv uv_tools npm cargo go flatpak
  dotfiles build stow settings groups_shell services summary

Notes:
  - "machine" may be used in --skip to skip loading machine config.
  - --capture is read-only and inspects the current machine state.
EOF
}

list_steps() {
    printf '%s\n' "${ALL_STEPS[@]}"
}

# ----------------------------------------------------------------------
# Arg parsing
# ----------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
        -n|--dry-run)
            DRY_RUN=1
            shift
            ;;
        -c|--config)
            [[ $# -ge 2 ]] || die "--config requires a file argument"
            CONFIG_FILE="$2"
            shift 2
            ;;
        --machine-config)
            [[ $# -ge 2 ]] || die "--machine-config requires a file argument"
            MACHINE_CONFIG_FILE="$2"
            shift 2
            ;;
        --only)
            [[ $# -ge 2 ]] || die "--only requires a comma-separated step list"
            ONLY_STEPS="$2"
            shift 2
            ;;
        --skip)
            [[ $# -ge 2 ]] || die "--skip requires a comma-separated step list"
            SKIP_STEPS="$2"
            shift 2
            ;;
        --list-steps)
            DO_LIST_STEPS=1
            shift
            ;;
        --capture)
            # Optional argument: if next token exists and is not an option, treat as file.
            if [[ $# -ge 2 && "$2" != -* ]]; then
                CAPTURE_OUT="$2"
                shift 2
            else
                CAPTURE_OUT="-"
                shift
            fi
            ;;
        -h|--help)
            DO_HELP=1
            shift
            ;;
        *)
            die "Unknown option: $1 (use --help)"
            ;;
        esac
    done
}

contains_step() {
    local needle="$1"
    local item
    for item in "${ALL_STEPS[@]}"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

csv_has() {
    local csv="$1"
    local needle="$2"
    local IFS=,
    local item
    for item in $csv; do
        item="${item#${item%%[![:space:]]*}}"
        item="${item%${item##*[![:space:]]}}"
        [[ -z "$item" ]] && continue
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

validate_step_list() {
    local csv="$1"
    local label="$2"
    local IFS=,
    local item
    [[ -z "$csv" ]] && return 0
    for item in $csv; do
        item="${item#${item%%[![:space:]]*}}"
        item="${item%${item##*[![:space:]]}}"
        [[ -z "$item" ]] && continue
        [[ "$item" == "machine" ]] && continue
        contains_step "$item" || die "Unknown step in $label: $item"
    done
}

should_run_step() {
    local step="$1"
    if [[ -n "$ONLY_STEPS" ]]; then
        csv_has "$ONLY_STEPS" "$step" || return 1
    fi
    if [[ -n "$SKIP_STEPS" ]]; then
        csv_has "$SKIP_STEPS" "$step" && return 1
    fi
    return 0
}

# ----------------------------------------------------------------------
# Command runner
# ----------------------------------------------------------------------
run_cmd() {
    local desc="$1"
    shift
    log_info "Running: $desc"
    if (( DRY_RUN )); then
        printf '[DRY-RUN]'
        printf ' %q' "$@"
        printf '\n'
        return 0
    fi
    "$@"
    local rc=$?
    if (( rc != 0 )); then
        log_error "Command failed (exit $rc): $desc"
        return "$rc"
    fi
    return 0
}

run_cmd_shell() {
    local desc="$1"
    local shell_cmd="$2"
    log_info "Running: $desc"
    if (( DRY_RUN )); then
        printf '[DRY-RUN] bash -c %q\n' "$shell_cmd"
        return 0
    fi
    bash -c "$shell_cmd"
    local rc=$?
    if (( rc != 0 )); then
        log_error "Command failed (exit $rc): $desc"
        return "$rc"
    fi
    return 0
}

# ----------------------------------------------------------------------
# Config loading
# ----------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

resolve_config_file() {
    if [[ -n "$CONFIG_FILE" ]]; then
        [[ -f "$CONFIG_FILE" ]] || die "Config file not found: $CONFIG_FILE"
        return 0
    fi

    local default_config="$SCRIPT_DIR/system-restore.conf"
    if [[ -f "$default_config" ]]; then
        CONFIG_FILE="$default_config"
        return 0
    fi

    local user_config="$HOME/.config/system-restore.conf"
    if [[ -f "$user_config" ]]; then
        CONFIG_FILE="$user_config"
        return 0
    fi

    CONFIG_FILE=""
}

resolve_machine_config_file() {
    if (( ! LOAD_MACHINE_CONFIG )); then
        MACHINE_CONFIG_FILE=""
        return 0
    fi

    if [[ -n "$MACHINE_CONFIG_FILE" ]]; then
        [[ -f "$MACHINE_CONFIG_FILE" ]] || die "Machine config file not found: $MACHINE_CONFIG_FILE"
        return 0
    fi

    # Repo-local takes precedence if present (keeps runs reproducible from repo).
    local repo_machine="$SCRIPT_DIR/system-restore.machine.conf"
    if [[ -f "$repo_machine" ]]; then
        MACHINE_CONFIG_FILE="$repo_machine"
        return 0
    fi

    # Config-specified or default path.
    local cfg="${MACHINE_CONFIG:-$HOME/.config/system-restore.machine.conf}"
    if [[ -f "$cfg" ]]; then
        MACHINE_CONFIG_FILE="$cfg"
        return 0
    fi

    MACHINE_CONFIG_FILE=""
}

load_configs() {
    resolve_config_file
    if [[ -n "$CONFIG_FILE" ]]; then
        log_info "Loading configuration from $CONFIG_FILE"
        # shellcheck disable=SC1090
        source "$CONFIG_FILE"
    else
        log_warn "No configuration file found. Using defaults/empty lists."
    fi

    # Ensure common user tool locations are available regardless of step selection.
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$HOME/go/bin:$PATH"


    # Backward compat: YAY_PACKAGES -> AUR_PACKAGES if AUR_PACKAGES empty.
    if (( ${#AUR_PACKAGES[@]} == 0 && ${#YAY_PACKAGES[@]} > 0 )); then
        AUR_PACKAGES=("${YAY_PACKAGES[@]}")
    fi

    # Respect --skip machine.
    if csv_has "$SKIP_STEPS" "machine" || csv_has "$ONLY_STEPS" "nomachine"; then
        LOAD_MACHINE_CONFIG=0
    fi
    # --only with no "machine" does not implicitly skip machine config; use --skip machine.

    resolve_machine_config_file
    if (( LOAD_MACHINE_CONFIG )) && [[ -n "$MACHINE_CONFIG_FILE" ]]; then
        log_info "Loading machine configuration from $MACHINE_CONFIG_FILE"
        # shellcheck disable=SC1090
        source "$MACHINE_CONFIG_FILE"
    else
        if (( LOAD_MACHINE_CONFIG )); then
            log_info "No machine configuration found (continuing without it)."
        else
            log_info "Machine configuration skipped."
        fi
    fi

    # Merge machine arrays.
    PACMAN_PACKAGES+=("${MACHINE_PACMAN_PACKAGES[@]}")
    AUR_PACKAGES+=("${MACHINE_AUR_PACKAGES[@]}")
    UV_TOOLS+=("${MACHINE_UV_TOOLS[@]}")
    NPM_PACKAGES+=("${MACHINE_NPM_PACKAGES[@]}")
    CARGO_TOOLS+=("${MACHINE_CARGO_TOOLS[@]}")
    GO_TOOLS+=("${MACHINE_GO_TOOLS[@]}")
    FLATPAK_APPS+=("${MACHINE_FLATPAK_APPS[@]}")
    BUILD_SOURCE_PAIRS+=("${MACHINE_BUILD_SOURCE_PAIRS[@]}")
    SYSTEMD_SYSTEM_ENABLE+=("${MACHINE_SYSTEMD_SYSTEM_ENABLE[@]}")
    SYSTEMD_USER_ENABLE+=("${MACHINE_SYSTEMD_USER_ENABLE[@]}")
    USER_GROUPS+=("${MACHINE_USER_GROUPS[@]}")

    # De-dup merged package/name lists while preserving order.
    dedup_array PACMAN_PACKAGES
    dedup_array AUR_PACKAGES
    dedup_array NPM_PACKAGES
    dedup_array CARGO_TOOLS
    dedup_array GO_TOOLS
    dedup_array FLATPAK_APPS
    dedup_array SYSTEMD_SYSTEM_ENABLE
    dedup_array SYSTEMD_USER_ENABLE
    dedup_array USER_GROUPS
}

dedup_array() {
    local -n _arr="$1"
    local -A seen=()
    local -a out=()
    local item
    for item in "${_arr[@]}"; do
        [[ -z "$item" ]] && continue
        if [[ -z "${seen[$item]+x}" ]]; then
            seen["$item"]=1
            out+=("$item")
        fi
    done
    _arr=("${out[@]}")
}

# ----------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------
ensure_error_log() {
    # Ensure log file exists / is writable when possible; don't fail dry-run on this.
    if (( DRY_RUN )); then
        return 0
    fi
    local dir
    dir="$(dirname "$ERROR_LOG")"
    if [[ ! -d "$dir" ]]; then
        mkdir -p "$dir" 2>/dev/null || true
    fi
    : >"$ERROR_LOG" 2>/dev/null || true
}

is_root() { [[ ${EUID:-$(id -u)} -eq 0 ]]; }

require_not_root() {
    if is_root; then
        printf 'ERROR: Do NOT run this script as root. Run as a normal user (sudo will be used when needed).\n' >&2
        exit 1
    fi
}

sudo_keepalive() {
    if (( DRY_RUN )); then
        log_info "[DRY-RUN] would refresh sudo credentials and start keepalive"
        return 0
    fi
    sudo -v || die "sudo authentication failed"
    # Keep-alive: update existing sudo timestamp until the script exits.
    while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &
}

array_is_empty() {
    local -n _a="$1"
    (( ${#_a[@]} == 0 ))
}

pkg_installed_pacman() {
    pacman -Qi "$1" >/dev/null 2>&1
}

ensure_dir() {
    local dir="$1"
    if [[ -d "$dir" ]]; then
        return 0
    fi
    run_cmd "Create directory $dir" mkdir -p "$dir"
}

# ----------------------------------------------------------------------
# Step: preflight
# ----------------------------------------------------------------------
step_preflight() {
    print_section "Preflight"
    ensure_error_log
    log_info "Dry run: $DRY_RUN"
    log_info "Config: ${CONFIG_FILE:-<none>}"
    log_info "Machine config: ${MACHINE_CONFIG_FILE:-<none>}"
    log_info "Error log: $ERROR_LOG"

    # Basic validation.
    if [[ -n "$CONFIG_FILE" && ! -f "$CONFIG_FILE" ]]; then
        die "Config file not found: $CONFIG_FILE"
    fi
    if (( LOAD_MACHINE_CONFIG )) && [[ -n "$MACHINE_CONFIG_FILE" && ! -f "$MACHINE_CONFIG_FILE" ]]; then
        die "Machine config file not found: $MACHINE_CONFIG_FILE"
    fi

    # Ensure PATH includes common user tool locations for later steps.
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$HOME/go/bin:$PATH"

    if ! command_exists bash; then
        die "bash is required"
    fi
    log_info "Preflight OK."
}

# ----------------------------------------------------------------------
# Step: sudo
# ----------------------------------------------------------------------
step_sudo() {
    print_section "Sudo / root guard"
    require_not_root
    sudo_keepalive
}

# ----------------------------------------------------------------------
# Step: mirrors
# ----------------------------------------------------------------------
step_mirrors() {
    print_section "Mirrors / reflector"
    if (( ! REFLECTOR_ENABLE )); then
        log_info "Reflector disabled (REFLECTOR_ENABLE=0). Skipping."
        return 0
    fi
    if ! command_exists reflector; then
        log_warn "reflector not found; skipping mirror update."
        return 0
    fi
    # REFLECTOR_ARGS is intentionally a string from config.
    # shellcheck disable=SC2086
    run_cmd "Update pacman mirrorlist with reflector" sudo reflector $REFLECTOR_ARGS
}

# ----------------------------------------------------------------------
# Step: pacman
# ----------------------------------------------------------------------
step_pacman() {
    print_section "Pacman packages"
    if array_is_empty PACMAN_PACKAGES; then
        log_info "No pacman packages configured."
        return 0
    fi
    if ! command_exists pacman; then
        log_warn "pacman not found; skipping pacman package install."
        return 0
    fi
    # shellcheck disable=SC2086
    run_cmd "Install pacman packages" sudo pacman -Syu $PACMAN_INSTALL_FLAGS --noconfirm "${PACMAN_PACKAGES[@]}"
}

# ----------------------------------------------------------------------
# Step: yay bootstrap
# ----------------------------------------------------------------------
step_yay() {
    print_section "yay (AUR helper)"
    if command_exists yay; then
        log_info "yay already installed."
        return 0
    fi
    if ! command_exists git || ! command_exists makepkg; then
        log_warn "git/makepkg not available; cannot bootstrap yay."
        return 0
    fi
    local tmpdir
    if (( DRY_RUN )); then
        log_info "[DRY-RUN] would clone https://aur.archlinux.org/yay.git and run makepkg -si --noconfirm"
        return 0
    fi
    tmpdir="$(mktemp -d)"
    run_cmd "Clone yay AUR repo" git clone --depth 1 https://aur.archlinux.org/yay.git "$tmpdir" || { rm -rf "$tmpdir"; return 1; }
    (
        cd "$tmpdir" || exit 1
        run_cmd "Build/install yay" makepkg -si --noconfirm
    )
    local rc=$?
    rm -rf "$tmpdir"
    return "$rc"
}

# ----------------------------------------------------------------------
# Step: AUR packages
# ----------------------------------------------------------------------
step_aur() {
    print_section "AUR packages"
    if array_is_empty AUR_PACKAGES; then
        log_info "No AUR packages configured."
        return 0
    fi
    if ! command_exists yay; then
        log_warn "yay not found; skipping AUR packages."
        return 0
    fi
    # shellcheck disable=SC2086
    run_cmd "Install AUR packages" yay -S $PACMAN_INSTALL_FLAGS --noconfirm "${AUR_PACKAGES[@]}"
}

# ----------------------------------------------------------------------
# Step: uv
# ----------------------------------------------------------------------
step_uv() {
    print_section "uv"
    if command_exists uv; then
        log_info "uv already installed."
        return 0
    fi
    if ! command_exists curl; then
        log_warn "curl not found; cannot install uv."
        return 0
    fi
    run_cmd_shell "Install uv" "curl -LsSf https://astral.sh/uv/install.sh | sh"
}

# ----------------------------------------------------------------------
# URL/command pair helpers (used by uv_tools and build)
# ----------------------------------------------------------------------
process_url_command_pair() {
    local url="$1"
    local cmd="$2"
    local tmpdir=""
    local clone_url="$url"
    local ref=""

    # Support URL#branch (or #tag) for git sources.
    if is_url "$url" && [[ "$url" == *#* ]]; then
        ref="${url##*#}"
        clone_url="${url%#*}"
    fi

    print_section "Build/install from $url"
    if [[ -d "$url" ]]; then
        tmpdir="$url"
        if (( DRY_RUN )); then
            printf '[DRY-RUN] (cd %q && bash -c %q)\n' "$tmpdir" "$cmd"
            return 0
        fi
        (
            cd "$tmpdir" || exit 1
            run_cmd "Run command in $url" bash -c "$cmd"
        )
        return $?
    fi

    if ! is_url "$clone_url"; then
        log_error "Source path does not exist and is not a URL: $url"
        return 1
    fi

    if (( DRY_RUN )); then
        if [[ -n "$ref" ]]; then
            printf '[DRY-RUN] git clone --depth 1 --branch %q %q <tmpdir> && (cd <tmpdir> && bash -c %q)\n' "$ref" "$clone_url" "$cmd"
        else
            printf '[DRY-RUN] git clone --depth 1 %q <tmpdir> && (cd <tmpdir> && bash -c %q)\n' "$clone_url" "$cmd"
        fi
        return 0
    fi

    tmpdir="$(mktemp -d)"
    local -a clone_cmd=(git clone --depth 1)
    if [[ -n "$ref" ]]; then
        clone_cmd+=(--branch "$ref")
    fi
    clone_cmd+=("$clone_url" "$tmpdir")

    if ! run_cmd "Clone $clone_url${ref:+ (branch $ref)}" "${clone_cmd[@]}"; then
        rm -rf "$tmpdir"
        return 1
    fi
    (
        cd "$tmpdir" || exit 1
        run_cmd "Run build command for $url" bash -c "$cmd"
    )
    local rc=$?
    rm -rf "$tmpdir"
    return "$rc"
}

process_interleaved_pairs() {
    local -n arr="$1"
    local total=${#arr[@]}
    local i=0
    while (( i < total )); do
        local url="${arr[i]}"
        if (( i + 1 >= total )); then
            log_error "Pair entry '$url' is missing a matching command."
            i=$((i + 1))
            continue
        fi
        local cmd="${arr[i+1]}"
        process_url_command_pair "$url" "$cmd" || true
        i=$((i + 2))
    done
}

# ----------------------------------------------------------------------
# Step: uv_tools
# ----------------------------------------------------------------------
step_uv_tools() {
    print_section "uv tools"
    if array_is_empty UV_TOOLS; then
        log_info "No uv tools configured."
        return 0
    fi
    if ! command_exists uv; then
        log_warn "uv not found; skipping uv tools."
        return 0
    fi

    local total=${#UV_TOOLS[@]}
    local i=0
    while (( i < total )); do
        local item="${UV_TOOLS[i]}"
        if is_url "$item" || [[ "$item" == /* || "$item" == ~* || "$item" == .* ]]; then
            # Treat as URL/path + command pair.
            if (( i + 1 >= total )); then
                log_error "UV tool entry '$item' is missing a matching command."
                i=$((i + 1))
                continue
            fi
            process_url_command_pair "$item" "${UV_TOOLS[i+1]}" || true
            i=$((i + 2))
            continue
        fi

        # Plain tool name. Skip if command exists already.
        if command_exists "$item"; then
            log_info "Skipping uv tool $item (already installed)"
        else
            run_cmd "Install uv tool $item" uv tool install "$item" || true
        fi
        i=$((i + 1))
    done
}

# ----------------------------------------------------------------------
# Step: npm
# ----------------------------------------------------------------------
step_npm() {
    print_section "npm global packages"
    if array_is_empty NPM_PACKAGES; then
        log_info "No npm global packages configured."
        return 0
    fi
    if ! command_exists npm; then
        log_warn "npm not found; skipping npm global packages."
        return 0
    fi
    run_cmd "Install global npm packages" npm install -g "${NPM_PACKAGES[@]}" || true
}

# ----------------------------------------------------------------------
# Step: cargo
# ----------------------------------------------------------------------
step_cargo() {
    print_section "cargo tools"
    if array_is_empty CARGO_TOOLS; then
        log_info "No cargo tools configured."
        return 0
    fi
    if ! command_exists cargo; then
        log_warn "cargo not found; skipping cargo tools."
        return 0
    fi
    local tool
    for tool in "${CARGO_TOOLS[@]}"; do
        [[ -z "$tool" ]] && continue
        # If tool looks like a crate name (no spaces), use cargo install. If it contains spaces,
        # treat it as a full command.
        if [[ "$tool" == *" "* ]]; then
            run_cmd_shell "Install cargo tool ($tool)" "$tool" || true
        else
            local bin_name="$tool"
            # crude binary name normalization for crates like cargo-foo (skip check) vs ripgrep
            if command_exists "$bin_name"; then
                log_info "Skipping cargo tool $tool (already installed)"
            else
                run_cmd "Install cargo tool $tool" cargo install "$tool" || true
            fi
        fi
    done
}

# ----------------------------------------------------------------------
# Step: go
# ----------------------------------------------------------------------
step_go() {
    print_section "go tools"
    if array_is_empty GO_TOOLS; then
        log_info "No go tools configured."
        return 0
    fi
    if ! command_exists go; then
        log_warn "go not found; skipping go tools."
        return 0
    fi
    local spec
    for spec in "${GO_TOOLS[@]}"; do
        [[ -z "$spec" ]] && continue
        # spec is expected to be module@version (e.g. github.com/ericm/yup@latest)
        local bin
        bin="$(basename "${spec%@*}")"
        if [[ -n "$bin" && "$bin" != "." && "$bin" != "/" ]] && command_exists "$bin"; then
            log_info "Skipping go tool $bin (already installed)"
        else
            run_cmd "Install go tool $spec" go install "$spec" || true
        fi
    done
}

# ----------------------------------------------------------------------
# Step: flatpak
# ----------------------------------------------------------------------
step_flatpak() {
    print_section "Flatpak apps"
    if array_is_empty FLATPAK_APPS; then
        log_info "No flatpak apps configured."
        return 0
    fi
    if ! command_exists flatpak; then
        log_warn "flatpak not found; skipping flatpak apps."
        return 0
    fi

    # Ensure flathub remote exists when installing apps.
    if ! flatpak remotes --columns=name 2>/dev/null | grep -qx 'flathub'; then
        run_cmd "Add flathub remote" sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true
    fi

    local app
    for app in "${FLATPAK_APPS[@]}"; do
        [[ -z "$app" ]] && continue
        if flatpak info "$app" >/dev/null 2>&1; then
            log_info "Skipping flatpak $app (already installed)"
        else
            run_cmd "Install flatpak $app" flatpak install -y --noninteractive flathub "$app" || true
        fi
    done
}

# ----------------------------------------------------------------------
# Step: dotfiles
# ----------------------------------------------------------------------
step_dotfiles() {
    print_section "Dotfiles"
    if [[ -z "$DOTFILES_REPO" ]]; then
        log_info "DOTFILES_REPO not set; skipping."
        return 0
    fi
    if ! command_exists git; then
        log_warn "git not found; cannot clone/update dotfiles."
        return 0
    fi

    if [[ -d "$DOTFILES_DIR/.git" ]]; then
        run_cmd "Update dotfiles in $DOTFILES_DIR" git -C "$DOTFILES_DIR" pull --ff-only || \
            log_warn "Dotfiles pull failed (you may need to resolve manually)."
        if [[ -n "$DOTFILES_BRANCH" ]]; then
            run_cmd "Checkout dotfiles branch $DOTFILES_BRANCH" git -C "$DOTFILES_DIR" checkout "$DOTFILES_BRANCH" || true
        fi
        return 0
    fi

    if [[ -e "$DOTFILES_DIR" && ! -d "$DOTFILES_DIR/.git" ]]; then
        log_error "DOTFILES_DIR exists but is not a git repo: $DOTFILES_DIR"
        return 1
    fi

    ensure_dir "$(dirname "$DOTFILES_DIR")"
    if [[ -n "$DOTFILES_BRANCH" ]]; then
        run_cmd "Clone dotfiles ($DOTFILES_BRANCH)" git clone --branch "$DOTFILES_BRANCH" --depth 1 "$DOTFILES_REPO" "$DOTFILES_DIR" || \
        run_cmd "Clone dotfiles (default branch)" git clone --depth 1 "$DOTFILES_REPO" "$DOTFILES_DIR"
    else
        run_cmd "Clone dotfiles" git clone --depth 1 "$DOTFILES_REPO" "$DOTFILES_DIR"
    fi
}

# ----------------------------------------------------------------------
# Step: build
# ----------------------------------------------------------------------
step_build() {
    print_section "Build from source"
    if array_is_empty BUILD_SOURCE_PAIRS; then
        log_info "No build-from-source entries configured."
        return 0
    fi
    process_interleaved_pairs BUILD_SOURCE_PAIRS
}

# ----------------------------------------------------------------------
# Step: stow
# ----------------------------------------------------------------------
step_stow() {
    print_section "Stow dotfiles"
    if ! command_exists stow; then
        log_warn "stow not found; skipping."
        return 0
    fi
    if [[ ! -d "$DOTFILES_DIR" ]]; then
        log_error "Dotfiles directory not found: $DOTFILES_DIR (run dotfiles step first)"
        return 1
    fi
    if [[ ! -d "$STOW_TARGET" ]]; then
        log_error "Stow target directory not found: $STOW_TARGET"
        return 1
    fi

    if (( STOW_RESTOW )); then
        # Unstow first (best-effort) then stow.
        if (( DRY_RUN )); then
            printf '[DRY-RUN] (cd %q && stow -D --target=%q .)\n' "$DOTFILES_DIR" "$STOW_TARGET"
            printf '[DRY-RUN] (cd %q && stow --target=%q .)\n' "$DOTFILES_DIR" "$STOW_TARGET"
            return 0
        fi
        (
            cd "$DOTFILES_DIR" || exit 1
            stow -D --target="$STOW_TARGET" . 2>>"$ERROR_LOG" || true
            run_cmd "Stow dotfiles to $STOW_TARGET" stow --target="$STOW_TARGET" .
        )
        local rc=$?
        if (( rc != 0 )); then
            log_error "Stow failed (possible conflicts). Resolve conflicts in $STOW_TARGET and re-run --only stow."
        fi
        return "$rc"
    else
        if (( DRY_RUN )); then
            printf '[DRY-RUN] (cd %q && stow --target=%q .)\n' "$DOTFILES_DIR" "$STOW_TARGET"
            return 0
        fi
        (
            cd "$DOTFILES_DIR" || exit 1
            run_cmd "Stow dotfiles to $STOW_TARGET" stow --target="$STOW_TARGET" .
        )
    fi
}

# ----------------------------------------------------------------------
# Step: settings
# ----------------------------------------------------------------------
step_settings() {
    print_section "System settings (locale/timezone/keymap)"
    local did=0

    if [[ -n "$TIMEZONE" ]]; then
        did=1
        if command_exists timedatectl; then
            run_cmd "Set timezone to $TIMEZONE" sudo timedatectl set-timezone "$TIMEZONE" || true
        else
            log_warn "timedatectl not found; cannot set timezone."
        fi
    else
        log_info "TIMEZONE empty; skipping."
    fi

    if [[ -n "$LOCALE" ]]; then
        did=1
        if command_exists localectl; then
            run_cmd "Set locale to $LOCALE" sudo localectl set-locale "LANG=$LOCALE" || true
        else
            log_warn "localectl not found; cannot set locale."
        fi
    else
        log_info "LOCALE empty; skipping."
    fi

    if [[ -n "$KEYMAP" ]]; then
        did=1
        if command_exists localectl; then
            run_cmd "Set keymap to $KEYMAP" sudo localectl set-keymap "$KEYMAP" || true
        else
            log_warn "localectl not found; cannot set keymap."
        fi
    else
        log_info "KEYMAP empty; skipping (no-op)."
    fi

    if (( did == 0 )); then
        log_info "No system settings configured."
    fi
}

# ----------------------------------------------------------------------
# Step: groups_shell
# ----------------------------------------------------------------------
step_groups_shell() {
    print_section "User groups and login shell"
    local user
    user="$(id -un)"

    if array_is_empty USER_GROUPS; then
        log_info "No user groups configured."
    else
        local group
        for group in "${USER_GROUPS[@]}"; do
            [[ -z "$group" ]] && continue
            if id -nG "$user" | tr ' ' '\n' | grep -qx "$group"; then
                log_info "User $user already in group $group"
            else
                run_cmd "Add $user to group $group" sudo usermod -aG "$group" "$user" || true
            fi
        done
        log_info "Note: group changes take effect on next login."
    fi

    if [[ -n "$LOGIN_SHELL" ]]; then
        local current_shell
        current_shell="$(getent passwd "$user" | awk -F: '{print $7}')"
        if [[ "$current_shell" == "$LOGIN_SHELL" ]]; then
            log_info "Login shell already set to $LOGIN_SHELL"
        else
            if [[ ! -e "$LOGIN_SHELL" ]]; then
                log_warn "Login shell not found on system: $LOGIN_SHELL (skipping chsh)"
            else
                run_cmd "Set login shell to $LOGIN_SHELL" sudo chsh -s "$LOGIN_SHELL" "$user" || true
            fi
        fi
    else
        log_info "LOGIN_SHELL empty; skipping."
    fi
}

# ----------------------------------------------------------------------
# Step: services
# ----------------------------------------------------------------------
is_systemd_available() {
    command_exists systemctl
}

unit_enabled_system() {
    local unit="$1"
    systemctl is-enabled --quiet "$unit" 2>/dev/null
}

unit_enabled_user() {
    local unit="$1"
    systemctl --user is-enabled --quiet "$unit" 2>/dev/null
}

step_services() {
    print_section "Systemd services"
    if ! is_systemd_available; then
        log_warn "systemctl not found; skipping services."
        return 0
    fi

    if array_is_empty SYSTEMD_SYSTEM_ENABLE; then
        log_info "No system units configured."
    else
        local unit
        for unit in "${SYSTEMD_SYSTEM_ENABLE[@]}"; do
            [[ -z "$unit" ]] && continue
            if (( DRY_RUN )); then
                if unit_enabled_system "$unit"; then
                    printf '[DRY-RUN] system unit already enabled: %s\n' "$unit"
                else
                    printf '[DRY-RUN] sudo systemctl enable %q\n' "$unit"
                fi
                continue
            fi
            if unit_enabled_system "$unit"; then
                log_info "System unit already enabled: $unit"
            else
                run_cmd "Enable system unit $unit" sudo systemctl enable "$unit" || true
            fi
        done
    fi

    if array_is_empty SYSTEMD_USER_ENABLE; then
        log_info "No user units configured."
    else
        local unit
        for unit in "${SYSTEMD_USER_ENABLE[@]}"; do
            [[ -z "$unit" ]] && continue
            if (( DRY_RUN )); then
                if unit_enabled_user "$unit"; then
                    printf '[DRY-RUN] user unit already enabled: %s\n' "$unit"
                else
                    printf '[DRY-RUN] systemctl --user enable %q\n' "$unit"
                fi
                continue
            fi
            if unit_enabled_user "$unit"; then
                log_info "User unit already enabled: $unit"
            else
                run_cmd "Enable user unit $unit" systemctl --user enable "$unit" || true
            fi
        done
    fi
}

# ----------------------------------------------------------------------
# Step: summary
# ----------------------------------------------------------------------
step_summary() {
    print_section "Summary"
    if (( DRY_RUN )); then
        log_info "Dry run complete. No changes were made."
    else
        log_info "System restore completed."
    fi

    if [[ -f "$ERROR_LOG" ]] && [[ -s "$ERROR_LOG" ]]; then
        local count
        count="$(wc -l < "$ERROR_LOG" | tr -d ' ')"
        log_warn "There were $count log line(s) in $ERROR_LOG. Review it for failures."
    else
        log_info "No errors logged."
    fi

    log_info "Reboot may be required for kernel/driver/group changes to take effect."
}

# ----------------------------------------------------------------------
# Capture / reconcile
# ----------------------------------------------------------------------
json_escape() {
    # Minimal escaping for strings used in config values (no newlines expected).
    local s="$1"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    printf '%s' "$s"
}

capture_list_pacman_native() {
    if command_exists pacman; then
        pacman -Qqen 2>/dev/null | sort -u
    fi
}

capture_list_pacman_aur() {
    if command_exists pacman; then
        pacman -Qqem 2>/dev/null | sort -u | grep -vx 'yay' || true
    fi
}

capture_list_flatpak() {
    if command_exists flatpak; then
        flatpak list --app --columns=application 2>/dev/null | sed '/^$/d' | sort -u
    fi
}

capture_list_npm() {
    if command_exists npm; then
        npm ls -g --depth=0 --json 2>/dev/null | python3 -c '
import json,sys
try:
    data=json.load(sys.stdin)
except Exception:
    sys.exit(0)
deps=data.get("dependencies",{})
skip = {"npm"}
# Avoid obvious dupes when the pacman package is present.
try:
    import subprocess
    pac = set(subprocess.check_output(["pacman","-Qqen"], text=True).split())
except Exception:
    pac = set()
if "gemini-cli" in pac:
    skip.add("@google/gemini-cli")
if "yarn" in pac:
    skip.add("yarn")
for k in sorted(deps.keys()):
    if k in skip:
        continue
    print(k)
' 2>/dev/null || true
    fi
}

capture_list_cargo() {
    if command_exists cargo; then
        cargo install --list 2>/dev/null | awk '/^[[:alnum:]_.-]+ v[0-9]/{print $1}' | sort -u
    fi
}

capture_list_go() {
    local gobin="${GOBIN:-$HOME/go/bin}"
    [[ -d "$gobin" ]] || return 0
    local f mod
    for f in "$gobin"/*; do
        [[ -x "$f" && -f "$f" ]] || continue
        mod=""
        if command_exists go; then
            mod="$(go version -m "$f" 2>/dev/null | awk '$1=="path"{print $2; exit}')"
        fi
        if [[ -n "$mod" ]]; then
            printf '%s@latest\n' "$mod"
        else
            printf '%s\n' "$(basename "$f")"
        fi
    done | sort -u
}

capture_list_uv() {
    if ! command_exists uv; then
        return 0
    fi
    uv tool list 2>/dev/null | awk '/^[^[:space:]-].* v[0-9]/{print $1}' | sort -u
}

# Known git-sourced uv tools (name -> "url<TAB>command")
uv_git_mapping() {
    case "$1" in
        transcriptor) printf '%s\t%s' 'https://github.com/jonnieey/transcriptor.git' 'uv tool install .' ;;
        pomopy)       printf '%s\t%s' 'https://github.com/jonnieey/pomopy.git' 'uv tool install .' ;;
        mpesa-tools)  printf '%s\t%s' 'https://github.com/jonnieey/mpesa-tools.git' 'uv tool install .' ;;
        tmpmail)      printf '%s\t%s' 'https://github.com/jonnieey/tmpmail.git' 'uv tool install .' ;;
        kegelpy)      printf '%s\t%s' 'https://github.com/jonnieey/kegelpy.git' 'uv tool install .' ;;
        textype)      printf '%s\t%s' 'https://github.com/jonnieey/textype.git' 'uv tool install .' ;;
        *) return 1 ;;
    esac
}

capture_list_systemd_system() {
    if command_exists systemctl; then
        systemctl list-unit-files --state=enabled --no-legend --no-pager 2>/dev/null | awk '{print $1}' | sort -u
    fi
}

capture_list_systemd_user() {
    if command_exists systemctl; then
        systemctl --user list-unit-files --state=enabled --no-legend --no-pager 2>/dev/null | awk '{print $1}' | sort -u
    fi
}

capture_groups() {
    local user
    user="$(id -un)"
    local g
    # Print non-primary groups plus primary? `groups` gives all; exclude username-like group if same as user.
    for g in $(id -nG "$user" 2>/dev/null); do
        [[ "$g" == "$user" ]] && continue
        printf '%s\n' "$g"
    done | sort -u
}

capture_locale() {
    local val=""
    if command_exists localectl; then
        val="$(localectl status 2>/dev/null | sed -n 's/^[[:space:]]*System Locale: LANG=//p' | head -1)"
    fi
    if [[ -z "$val" && -n "${LANG:-}" ]]; then
        val="$LANG"
    fi
    printf '%s\n' "$val"
}

capture_timezone() {
    if command_exists timedatectl; then
        timedatectl show -p Timezone --value 2>/dev/null || true
    else
        readlink -f /etc/localtime 2>/dev/null | sed 's#^.*/zoneinfo/##' || true
    fi
}

capture_keymap() {
    if command_exists localectl; then
        local val
        val="$(localectl status 2>/dev/null | sed -n 's/^[[:space:]]*VC Keymap: //p' | head -1)"
        [[ "$val" == "(unset)" ]] && val=""
        printf '%s\n' "$val"
    fi
}

is_machine_pkg_pacman() {
    local p="$1"
    case "$p" in
        linux|linux-firmware|linux-headers|linux-lts|linux-lts-headers|linux-zen|linux-zen-headers|linux-hardened|linux-hardened-headers) return 0 ;;
        grub|efibootmgr|intel-ucode|amd-ucode|intel-media-driver|vulkan-intel|mesa) return 0 ;;
        v4l2loopback-dkms|v4l2loopback-utils|acpi|acpid|tlp|powertop) return 0 ;;
        virtualbox|virtualbox-host-modules-arch|virtualbox-guest-utils|android-tools) return 0 ;;
        nvidia|nvidia-utils|nvidia-settings|broadcom-wl) return 0 ;;
    esac
    return 1
}

is_machine_pkg_aur() {
    local p="$1"
    case "$p" in
        acpilight|v4l2loopback-dc-dkms|droidcam|android-platform|android-sdk|android-sdk-build-tools|android-sdk-cmdline-tools-latest|android-sdk-platform-tools) return 0 ;;
        android-ndk*|android-emulator*) return 0 ;;
    esac
    return 1
}

is_machine_service_system() {
    local s="$1"
    case "$s" in
        battery-thresholds.service) return 0 ;;
    esac
    return 1
}

emit_bash_array() {
    local name="$1"; shift
    local -a items=("$@")
    printf '%s=(\n' "$name"
    local it
    for it in "${items[@]}"; do
        printf '    %q\n' "$it"
    done
    printf ')\n'
}

do_capture() {
    local out="$1" # "-" for stdout, else file path

    local -a pac_all=() aur_all=() uv_all=() npm_all=() cargo_all=() go_all=() flatpak_all=()
    local -a svc_sys_all=() svc_user_all=() groups_all=()

    mapfile -t pac_all < <(capture_list_pacman_native)
    mapfile -t aur_all < <(capture_list_pacman_aur)
    mapfile -t uv_all < <(capture_list_uv)
    mapfile -t npm_all < <(capture_list_npm)
    mapfile -t cargo_all < <(capture_list_cargo)
    mapfile -t go_all < <(capture_list_go)
    mapfile -t flatpak_all < <(capture_list_flatpak)
    mapfile -t svc_sys_all < <(capture_list_systemd_system)
    mapfile -t svc_user_all < <(capture_list_systemd_user)
    mapfile -t groups_all < <(capture_groups)

    # Reconcile: remove known dupes from AUR (prefer uv/go).
    local -a aur_filtered=()
    local p
    for p in "${aur_all[@]}"; do
        case "$p" in
            beancount)
                # prefer uv tool
                continue
                ;;
            yup-git)
                # prefer go binary
                continue
                ;;
            mpvc)
                # prefer mpvc-git when both present
                if printf '%s\n' "${aur_all[@]}" | grep -qx 'mpvc-git'; then
                    continue
                fi
                ;;
        esac
        aur_filtered+=("$p")
    done
    aur_all=("${aur_filtered[@]}")

    # Ensure go tool for yup is present if yup binary exists.
    if [[ -x "$HOME/go/bin/yup" ]]; then
        local has_yup=0
        for p in "${go_all[@]}"; do [[ "$p" == *"ericm/yup"* ]] && has_yup=1; done
        if (( ! has_yup )); then
            go_all+=("github.com/ericm/yup@latest")
        fi
    fi

    # Also make sure beancount is in uv list if it was only in AUR before (it is on this machine).
    # (capture_list_uv already gets it.)

    # Partition machine-specific.
    local -a pac_base=() pac_machine=() aur_base=() aur_machine=()
    local -a svc_sys_base=() svc_sys_machine=()
    for p in "${pac_all[@]}"; do
        if is_machine_pkg_pacman "$p"; then pac_machine+=("$p"); else pac_base+=("$p"); fi
    done
    for p in "${aur_all[@]}"; do
        if is_machine_pkg_aur "$p"; then aur_machine+=("$p"); else aur_base+=("$p"); fi
    done
    for p in "${svc_sys_all[@]}"; do
        if is_machine_service_system "$p"; then svc_sys_machine+=("$p"); else svc_sys_base+=("$p"); fi
    done

    local locale_val tz_val keymap_val shell_val
    locale_val="$(capture_locale)"
    tz_val="$(capture_timezone)"
    keymap_val="$(capture_keymap)"
    shell_val="${SHELL:-}"

    local ts
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date)"

    render_base_config() {
        cat <<EOF
# system-restore.conf
# Generated/maintained for system-restore.sh
# This file is bash-sourced as declarative data (no side effects).
# Regenerate with: ./system-restore.sh --capture system-restore.conf

# --- Metadata / paths ---
DOTFILES_REPO=${DOTFILES_REPO@Q}
DOTFILES_BRANCH=${DOTFILES_BRANCH@Q}
DOTFILES_DIR=${DOTFILES_DIR@Q}
STOW_TARGET=${STOW_TARGET@Q}
STOW_RESTOW=${STOW_RESTOW}

# --- Behavior ---
PACMAN_INSTALL_FLAGS=${PACMAN_INSTALL_FLAGS@Q}
ERROR_LOG=${ERROR_LOG@Q}

# --- Packages (base / portable) ---
EOF
        emit_bash_array "PACMAN_PACKAGES" "${pac_base[@]}"
        echo
        cat <<'EOF'
# AUR packages (base / portable)
EOF
        emit_bash_array "AUR_PACKAGES" "${aur_base[@]}"
        echo
        cat <<'EOF'
# uv tools (names; git/URL tools may need manual pair entries)
# Format: "toolname" OR "https://github.com/user/repo.git" "uv tool install ."
EOF
        printf 'UV_TOOLS=(\n'
        local _uv
        for _uv in "${uv_all[@]}"; do
            local _map
            if _map="$(uv_git_mapping "$_uv")"; then
                local _url _cmd
                _url="${_map%%$'\t'*}"
                _cmd="${_map#*$'\t'}"
                printf '    %q %q\n' "$_url" "$_cmd"
            else
                printf '    %q\n' "$_uv"
            fi
        done
        printf ')\n'
        echo
        cat <<'EOF'
# Global npm packages
EOF
        emit_bash_array "NPM_PACKAGES" "${npm_all[@]}"
        echo
        cat <<'EOF'
# Cargo tools (crate names or install commands; best-effort)
EOF
        emit_bash_array "CARGO_TOOLS" "${cargo_all[@]}"
        echo
        cat <<'EOF'
# Go tools (module@version install specs; best-effort)
EOF
        emit_bash_array "GO_TOOLS" "${go_all[@]}"
        echo
        cat <<'EOF'
# Flatpak apps (application IDs)
EOF
        emit_bash_array "FLATPAK_APPS" "${flatpak_all[@]}"
        echo
        cat <<'EOF'
# Build from source (url-or-path, command) pairs.
# Keep local/path-specific entries intentional/manual.
EOF
        emit_bash_array "BUILD_SOURCE_PAIRS" "${BUILD_SOURCE_PAIRS[@]}"
        echo
        cat <<'EOF'
# --- System state (portable/user choices) ---
EOF
        emit_bash_array "SYSTEMD_SYSTEM_ENABLE" "${svc_sys_base[@]}"
        echo
        emit_bash_array "SYSTEMD_USER_ENABLE" "${svc_user_all[@]}"
        echo
        emit_bash_array "USER_GROUPS" "${groups_all[@]}"
        echo
        printf 'LOGIN_SHELL=%q\n' "$shell_val"
        echo
        cat <<'EOF'
# --- System settings (empty = no-op) ---
EOF
        printf 'LOCALE=%q\n' "$locale_val"
        printf 'TIMEZONE=%q\n' "$tz_val"
        printf 'KEYMAP=%q\n' "$keymap_val"
        echo
        cat <<'EOF'
# --- Mirror/reflector (optional; runs before pacman when configured) ---
REFLECTOR_ENABLE=0
REFLECTOR_ARGS="--latest 10 --protocol https --sort rate --save /etc/pacman.d/mirrorlist"

# --- Optional machine-specific overlay ---
# The script also auto-loads ./system-restore.machine.conf when present.
MACHINE_CONFIG="${MACHINE_CONFIG:-$HOME/.config/system-restore.machine.conf}"
EOF
    }

    render_machine_config() {
        cat <<EOF
# system-restore.machine.conf
# Machine/hardware-specific overlay for system-restore.sh
# This file is bash-sourced as declarative data (no side effects).
# Keep only machine-tied items here (kernel/bootloader/drivers/VM/SDK/hardware services).

EOF
        emit_bash_array "MACHINE_PACMAN_PACKAGES" "${pac_machine[@]}"
        echo
        emit_bash_array "MACHINE_AUR_PACKAGES" "${aur_machine[@]}"
        echo
        emit_bash_array "MACHINE_SYSTEMD_SYSTEM_ENABLE" "${svc_sys_machine[@]}"
        echo
        emit_bash_array "MACHINE_SYSTEMD_USER_ENABLE"
        echo
        emit_bash_array "MACHINE_USER_GROUPS"
        echo
        cat <<'EOF'
# Machine-specific build/source pairs (optional)
MACHINE_BUILD_SOURCE_PAIRS=()
EOF
    }

    if [[ "$out" == "-" ]]; then
        render_base_config
        return 0
    fi

    local out_dir
    out_dir="$(dirname "$out")"
    mkdir -p "$out_dir"
    render_base_config > "$out"
    log_info "Wrote base config to $out"

    # Write machine config next to base config.
    local machine_out
    machine_out="$(dirname "$out")/system-restore.machine.conf"
    render_machine_config > "$machine_out"
    log_info "Wrote machine config to $machine_out"
}

# ----------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------
run_step() {
    local step="$1"
    case "$step" in
        preflight) step_preflight ;;
        sudo) step_sudo ;;
        mirrors) step_mirrors ;;
        pacman) step_pacman ;;
        yay) step_yay ;;
        aur) step_aur ;;
        uv) step_uv ;;
        uv_tools) step_uv_tools ;;
        npm) step_npm ;;
        cargo) step_cargo ;;
        go) step_go ;;
        flatpak) step_flatpak ;;
        dotfiles) step_dotfiles ;;
        build) step_build ;;
        stow) step_stow ;;
        settings) step_settings ;;
        groups_shell) step_groups_shell ;;
        services) step_services ;;
        summary) step_summary ;;
        *) die "Unknown step: $step" ;;
    esac
}

main() {
    parse_args "$@"

    if (( DO_HELP )); then
        usage
        exit 0
    fi

    if (( DO_LIST_STEPS )); then
        list_steps
        exit 0
    fi

    validate_step_list "$ONLY_STEPS" "--only"
    validate_step_list "$SKIP_STEPS" "--skip"

    # If machine config is explicitly skipped, mark early so load_configs respects it.
    if csv_has "$SKIP_STEPS" "machine"; then
        LOAD_MACHINE_CONFIG=0
    fi

    if [[ -n "$CAPTURE_OUT" ]]; then
        # Capture is read-only. Load config for defaults (dotfiles/build settings) but don't require sudo.
        load_configs
        do_capture "$CAPTURE_OUT"
        exit 0
    fi

    load_configs

    local step
    for step in "${ALL_STEPS[@]}"; do
        if should_run_step "$step"; then
            run_step "$step"
        else
            log_info "Skipping step: $step"
        fi
    done
}

main "$@"
