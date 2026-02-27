#!/usr/bin/env bash
set -u
set -o pipefail

DRY_RUN=0
CONFIG_FILE=""

PACMAN_PACKAGES=()
YAY_PACKAGES=()
UV_TOOLS=()
NPM_PACKAGES=()
BUILD_SOURCE_PAIRS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
    --dry-run | -n)
        DRY_RUN=1
        shift
        ;;
    --config | -c)
        if [[ -n "$2" ]]; then
            CONFIG_FILE="$2"
            shift 2
        else
            echo "ERROR: --config requires a file argument"
            exit 1
        fi
        ;;
    *)
        echo "Unknown option: $1"
        exit 1
        ;;
    esac
done

# ----------------------------------------------------------------------
# Load configuration
# ----------------------------------------------------------------------
# If no config file given, try default locations
if [[ -z "$CONFIG_FILE" ]]; then
    # Same directory as script
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    default_config="$script_dir/system-restore.conf"
    if [[ -f "$default_config" ]]; then
        CONFIG_FILE="$default_config"
    else
        # Fallback to user's config directory
        user_config="$HOME/.config/system-restore.conf"
        if [[ -f "$user_config" ]]; then
            CONFIG_FILE="$user_config"
        fi
    fi
fi

if [[ -n "$CONFIG_FILE" && -f "$CONFIG_FILE" ]]; then
    echo "Loading configuration from $CONFIG_FILE"
    source "$CONFIG_FILE"
else
    echo "WARNING: No configuration file found. Using empty package lists."
fi

# ----------------------------------------------------------------------
# Constants
# ----------------------------------------------------------------------
ERROR_LOG="$HOME/setup_errors.log"
>"$ERROR_LOG"

export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"

# ----------------------------------------------------------------------
# Utility functions
# ----------------------------------------------------------------------
print_section() { echo -e "\n==> $1"; }
command_exists() { command -v "$1" &>/dev/null; }
is_url() { [[ "$1" =~ ^https?:// ]]; }

log_error() {
    echo "ERROR: $1" | tee -a "$ERROR_LOG"
}

run_cmd() {
    local desc="$1"
    shift
    echo "Running: $desc"
    if ((DRY_RUN)); then
        echo "[DRY-RUN] $*"
        return 0
    fi
    "$@" 2>>"$ERROR_LOG" || log_error "Command failed: $desc"
}

install_from_array() {
    local section="$1"
    shift
    local cmd=("$@")
    local array_name="${cmd[-1]}"
    unset 'cmd[-1]'
    local -n arr="$array_name"

    print_section "$section"
    ((${#arr[@]} == 0)) && {
        echo "Nothing to install."
        return
    }
    run_cmd "$section" "${cmd[@]}" "${arr[@]}"
}

get_configs() {
    local uri="https://github.com/jonnieey/dotfiles.git"
    if [[ -d "$HOME/.dotfiles" ]]; then
        run_cmd "Updating dotfiles" git -C "$HOME/.dotfiles" pull
    else
        run_cmd "Cloning dotfiles" git clone "$uri" "$HOME/.dotfiles"
    fi
}

process_url_command_pair() {
    local url="$1"
    local cmd="$2"
    local tmpdir

    print_section "Building from $url"
    if [[ -d "$url" ]]; then
        tmpdir=$url
        (
            cd "$tmpdir" || exit
            run_cmd "Running build command for $url" bash -c "$cmd"
        )
    else
        tmpdir=$(mktemp -d)
        run_cmd "Cloning $url" git clone --depth 1 "$url" "$tmpdir"
        (
            cd "$tmpdir" || exit
            run_cmd "Running build command for $url" bash -c "$cmd"
        )
        run_cmd "Cleaning up $tmpdir" rm -rf "$tmpdir"
    fi
}

process_interleaved_pairs() {
    local -n arr="$1"
    local total=${#arr[@]}
    for ((i = 0; i < total; i += 2)); do
        local url="${arr[i]}"
        if ((i + 1 >= total)); then
            log_error "URL '$url' missing matching command."
            continue
        fi
        process_url_command_pair "$url" "${arr[i + 1]}"
    done
}

install_pacman_packages() {
    install_from_array \
        "Installing pacman packages" \
        sudo pacman -Sy --needed --noconfirm \
        PACMAN_PACKAGES
}

install_yay() {
    print_section "Checking for yay"
    if command_exists yay; then
        echo "yay already installed."
        return
    fi
    process_url_command_pair \
        "https://aur.archlinux.org/yay.git" \
        "makepkg -si --noconfirm"
}

install_uv() {
    print_section "Checking for uv"
    if command_exists uv; then
        echo "uv already installed."
        return
    fi
    run_cmd "Installing uv" bash -c "curl -LsSf https://astral.sh/uv/install.sh | sh"
}

install_yay_packages() {
    install_from_array \
        "Installing AUR packages" \
        yay -S --needed --noconfirm \
        YAY_PACKAGES
}

install_uv_tools() {
    print_section "Installing uv tools"
    local total=${#UV_TOOLS[@]}
    ((total == 0)) && {
        echo "Nothing to install."
        return
    }
    for ((i = 0; i < total; )); do
        local item="${UV_TOOLS[i]}"
        if is_url "$item"; then
            if ((i + 1 >= total)); then
                log_error "URL '$item' missing matching command."
                ((i++))
                continue
            fi
            process_url_command_pair "$item" "${UV_TOOLS[i + 1]}"
            ((i += 2))
        else
            if command_exists "$item"; then
                echo "Skipping $item (already installed)"
            else
                run_cmd "Installing $item via uv" uv tool install "$item"
            fi
            ((i++))
        fi
    done
}

install_npm_packages() {
    install_from_array \
        "Installing global npm packages" \
        npm install -g \
        NPM_PACKAGES
}

install_build_from_source() {
    print_section "Building from source"
    process_interleaved_pairs BUILD_SOURCE_PAIRS
}

apply_config() {
    run_cmd "Updating stow" bash -c 'cd "$HOME/.dotfiles" || return; stow -D .; stow .'
}

run_as_root() {
    run_cmd "Running as root? DONT" bash -c 'if [[ $EUID -eq 0 ]]; then echo "Do NOT run this script as root."; exit 1; fi'
}

ask_for_password() {
    run_cmd "Ask for admin password" bash -c 'sudo -v; while true; do sudo -n true sleep 60 kill -0 "$$" || exit; done 2>/dev/null &'
}

main() {
    echo "Starting system setup"
    echo "Errors logged to: $ERROR_LOG"
    run_as_root
    ask_for_password
    install_pacman_packages
    install_yay
    install_uv
    install_yay_packages
    install_uv_tools
    install_npm_packages
    get_configs
    install_build_from_source
    apply_config
    echo -e "\nSetup completed!"
    echo -e "REBOOT TO APPLY CHANGES"
}

main
