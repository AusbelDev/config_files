#!/bin/bash

set -euo pipefail

# Pinned tool versions (overridable via environment variables)
NVIM_VERSION="${NVIM_VERSION:-stable}"
TREE_SITTER_VERSION="${TREE_SITTER_VERSION:-0.27.3}"
BAT_VERSION="${BAT_VERSION:-0.24.0}"
LSD_VERSION="${LSD_VERSION:-1.1.2}"
DELTA_VERSION="${DELTA_VERSION:-0.22.0}"
CARAPACE_VERSION="${CARAPACE_VERSION:-1.8.6}"
NVM_VERSION="${NVM_VERSION:-0.40.1}"
RUFF_VERSION="${RUFF_VERSION:-0.17.6}"
JIRA_HOST="${JIRA_HOST:-jira.jeppesensystems.com}"

# Colors
GREEN="\e[32m"
BLUE="\e[34m"
RED="\e[31m"
NC="\e[0m"

log() {
    echo -e "${GREEN}[+] $1${NC}"
}

info() {
    echo -e "${BLUE}[i] $1${NC}"
}

error() {
    echo -e "${RED}[!] $1${NC}" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --no-nvim        Skip Neovim installation and configuration
  --no-node        Skip NVM and Node.js installation
  --no-ai          Skip Claude Code, Codex CLI, and Atlassian Jira MCP installation
  --no-pre-commit  Skip Ruff installation and global Git PEP 8 pre-commit hook setup
  -h, --help       Show this help message

Environment variables:
  NVIM_VERSION         (default: ${NVIM_VERSION})
  TREE_SITTER_VERSION  (default: ${TREE_SITTER_VERSION})
  BAT_VERSION          (default: ${BAT_VERSION})
  LSD_VERSION          (default: ${LSD_VERSION})
  DELTA_VERSION        (default: ${DELTA_VERSION})
  CARAPACE_VERSION     (default: ${CARAPACE_VERSION})
  NVM_VERSION          (default: ${NVM_VERSION})
  RUFF_VERSION         (default: ${RUFF_VERSION})
  JIRA_HOST            (default: ${JIRA_HOST})
  JIRA_TOKEN           (optional; required to configure Atlassian Jira MCP)
EOF
}

# Parse options
INSTALL_NVIM=true
INSTALL_NODE=true
INSTALL_AI=true
INSTALL_PRE_COMMIT=true
for arg in "$@"; do
    case "$arg" in
        --no-nvim)
            INSTALL_NVIM=false
            ;;
        --no-node)
            INSTALL_NODE=false
            ;;
        --no-ai)
            INSTALL_AI=false
            ;;
        --no-pre-commit)
            INSTALL_PRE_COMMIT=false
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            error "Unknown option: $arg (use --help for usage)"
            ;;
    esac
done

# Resolve dotfiles directory early (handles symlinks and protects against cwd changes)
SCRIPT_PATH="$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || readlink -f "${BASH_SOURCE[0]}")"
DOTFILES_DIR="$(cd "$(dirname "$SCRIPT_PATH")/.." && pwd)"

# Managed temp directory cleaned up on exit
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 1. Environment Detection & Prep
# -----------------------------------------------------------------------------
OS_TYPE="$(uname -s)"
if [ "$OS_TYPE" != "Linux" ]; then
    error "This script is optimized for Linux (specifically Oracle Linux 8)."
fi

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64)
        MUSL_ARCH="x86_64"
        NVIM_ARCH="x86_64"
        TS_ARCH="x64"
        CARAPACE_ARCH="amd64"
        DELTA_TARGET="x86_64-unknown-linux-musl"
        ;;
    aarch64|arm64)
        MUSL_ARCH="aarch64"
        NVIM_ARCH="arm64"
        TS_ARCH="arm64"
        CARAPACE_ARCH="arm64"
        DELTA_TARGET="aarch64-unknown-linux-gnu"
        ;;
    *)
        error "Unsupported architecture: $ARCH"
        ;;
esac

if ! command -v dnf &>/dev/null; then
    error "dnf is required (Oracle Linux 8 / RHEL 8)."
fi

# Detect if running as root
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    if ! command -v sudo &>/dev/null; then
        error "sudo is required when running as a non-root user."
    fi
    SUDO="sudo"
    info "Running as non-root user. Using sudo for system commands."
else
    info "Running as root."
fi

# 2. System Packages (Oracle Linux 8 / RHEL 8)
# -----------------------------------------------------------------------------
log "Installing system dependencies..."

# Enable EPEL (Oracle Linux ships oracle-epel-release-el<major>)
EL_MAJOR=""
if [ -r /etc/os-release ]; then
    EL_MAJOR="$(. /etc/os-release && v="${VERSION_ID:-}" && printf '%s' "${v%%.*}")"
fi
ORACLE_EPEL_PKG="oracle-epel-release-el${EL_MAJOR:-8}"

if ! rpm -q epel-release >/dev/null 2>&1 && ! rpm -q "$ORACLE_EPEL_PKG" >/dev/null 2>&1; then
    log "Enabling EPEL repository..."
    if [ -f /etc/oracle-release ]; then
        $SUDO dnf install -y "$ORACLE_EPEL_PKG" || $SUDO dnf install -y epel-release
    else
        $SUDO dnf install -y epel-release
    fi
fi

# util-linux-user is needed for 'chsh'
# glibc-langpack-en is needed for locales in minimal containers
# libatomic is needed by Node.js / native tooling on OL8
REQUIRED_PKGS=(
    zsh git curl unzip tar
    util-linux-user glibc-langpack-en libatomic
    gcc make
    ripgrep fd-find fontconfig
)

log "Installing base packages..."
$SUDO dnf install -y "${REQUIRED_PKGS[@]}"

# Fix Locales (Common issue in minimal docker containers)
if command -v localedef &>/dev/null; then
    if ! locale -a 2>/dev/null | grep -qi '^en_US\.utf-\?8$'; then
        log "Generating en_US.UTF-8 locale..."
        $SUDO localedef -i en_US -f UTF-8 en_US.UTF-8 || true
    fi
    export LANG=en_US.UTF-8
    export LC_ALL=en_US.UTF-8
fi

# 3. Modern Tool Installation (Binaries)
# -----------------------------------------------------------------------------
# We install binaries manually to get recent versions without Homebrew overhead

BIN_DIR="$HOME/.local/bin"
mkdir -p "$BIN_DIR"
export PATH="$BIN_DIR:$PATH"

# --- Neovim ---
install_neovim() {
    local nvim_tar="nvim-linux-${NVIM_ARCH}.tar.gz"
    local nvim_url="https://github.com/neovim/neovim/releases/download/${NVIM_VERSION}/${nvim_tar}"
    local prebuilt_dir="$TMP_DIR/nvim-prebuilt"

    mkdir -p "$prebuilt_dir"
    log "Downloading prebuilt Neovim (${NVIM_VERSION}, ${NVIM_ARCH})..."
    if curl -fsSL -o "$TMP_DIR/$nvim_tar" "$nvim_url" \
        && tar xzf "$TMP_DIR/$nvim_tar" -C "$prebuilt_dir" \
        && "$prebuilt_dir/nvim-linux-${NVIM_ARCH}/bin/nvim" --version &>/dev/null; then
        log "Installing prebuilt Neovim into $HOME/.local..."
        cp -rf "$prebuilt_dir/nvim-linux-${NVIM_ARCH}/." "$HOME/.local/"
        return 0
    fi

    info "Prebuilt Neovim binary unavailable or incompatible with system glibc; building from source..."
    $SUDO dnf install -y cmake gcc gcc-c++ make gettext curl git
    $SUDO dnf install -y ninja-build || info "ninja-build unavailable; falling back to Make."
    (
        git clone --depth 1 --branch "$NVIM_VERSION" https://github.com/neovim/neovim.git "$TMP_DIR/neovim"
        cd "$TMP_DIR/neovim"
        make -j"$(nproc)" CMAKE_BUILD_TYPE=RelWithDebInfo CMAKE_INSTALL_PREFIX="$HOME/.local"
        make install
    )
}

install_tree_sitter_cli() {
    local ts_zip="tree-sitter-cli-linux-${TS_ARCH}.zip"
    local ts_url="https://github.com/tree-sitter/tree-sitter/releases/download/v${TREE_SITTER_VERSION}/${ts_zip}"
    local prebuilt_dir="$TMP_DIR/tree-sitter-prebuilt"

    mkdir -p "$prebuilt_dir"
    log "Downloading prebuilt tree-sitter-cli v${TREE_SITTER_VERSION} (${TS_ARCH})..."
    if curl -fsSL -o "$TMP_DIR/$ts_zip" "$ts_url" \
        && unzip -oq "$TMP_DIR/$ts_zip" -d "$prebuilt_dir" \
        && chmod +x "$prebuilt_dir/tree-sitter" \
        && "$prebuilt_dir/tree-sitter" --version &>/dev/null; then
        log "Installing prebuilt tree-sitter-cli into $BIN_DIR..."
        mv "$prebuilt_dir/tree-sitter" "$BIN_DIR/tree-sitter"
        return 0
    fi

    info "Prebuilt tree-sitter-cli unavailable or incompatible with system glibc; building with Cargo..."
    local cargo_bin=""
    if command -v cargo &>/dev/null; then
        cargo_bin="$(command -v cargo)"
    elif [ -x "$HOME/.cargo/bin/cargo" ]; then
        cargo_bin="$HOME/.cargo/bin/cargo"
    else
        log "Installing Rust toolchain via rustup to build tree-sitter-cli..."
        curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs | sh -s -- -y --no-modify-path
        cargo_bin="$HOME/.cargo/bin/cargo"
    fi

    "$cargo_bin" install --locked tree-sitter-cli --version "$TREE_SITTER_VERSION" --root "$HOME/.local" \
        || info "Warning: Failed to build tree-sitter-cli; Neovim Treesitter parser installation may fail."
}

if [ "$INSTALL_NVIM" = true ]; then
    if ! command -v nvim &>/dev/null; then
        install_neovim
    else
        log "Neovim already installed."
    fi

    if ! command -v tree-sitter &>/dev/null; then
        install_tree_sitter_cli
    else
        log "tree-sitter-cli already installed."
    fi
else
    info "Skipping Neovim installation (--no-nvim)."
fi

# --- Bat (Viewer) ---
if ! command -v bat &>/dev/null; then
    log "Installing Bat ${BAT_VERSION} (${MUSL_ARCH})..."
    BAT_TAR="bat-v${BAT_VERSION}-${MUSL_ARCH}-unknown-linux-musl.tar.gz"
    BAT_URL="https://github.com/sharkdp/bat/releases/download/v${BAT_VERSION}/${BAT_TAR}"

    curl -fsSL -o "$TMP_DIR/$BAT_TAR" "$BAT_URL"
    tar xzf "$TMP_DIR/$BAT_TAR" -C "$TMP_DIR"
    mv "$TMP_DIR/bat-v${BAT_VERSION}-${MUSL_ARCH}-unknown-linux-musl/bat" "$BIN_DIR/"
else
    log "Bat already installed."
fi

# --- LSD (Ls Deluxe) ---
if ! command -v lsd &>/dev/null; then
    log "Installing LSD ${LSD_VERSION} (${MUSL_ARCH})..."
    LSD_TAR="lsd-v${LSD_VERSION}-${MUSL_ARCH}-unknown-linux-musl.tar.gz"
    LSD_URL="https://github.com/lsd-rs/lsd/releases/download/v${LSD_VERSION}/${LSD_TAR}"

    curl -fsSL -o "$TMP_DIR/$LSD_TAR" "$LSD_URL"
    tar xzf "$TMP_DIR/$LSD_TAR" -C "$TMP_DIR"
    mv "$TMP_DIR/lsd-v${LSD_VERSION}-${MUSL_ARCH}-unknown-linux-musl/lsd" "$BIN_DIR/"
else
    log "LSD already installed."
fi

# --- Delta (Git Diff Pager) ---
if ! command -v delta &>/dev/null; then
    log "Installing git-delta ${DELTA_VERSION} (${DELTA_TARGET})..."
    DELTA_DIR="delta-${DELTA_VERSION}-${DELTA_TARGET}"
    DELTA_TAR="${DELTA_DIR}.tar.gz"
    DELTA_URL="https://github.com/dandavison/delta/releases/download/${DELTA_VERSION}/${DELTA_TAR}"

    curl -fsSL -o "$TMP_DIR/$DELTA_TAR" "$DELTA_URL"
    tar xzf "$TMP_DIR/$DELTA_TAR" -C "$TMP_DIR"
    mv "$TMP_DIR/${DELTA_DIR}/delta" "$BIN_DIR/"
else
    log "git-delta already installed."
fi

# --- Zoxide (Smarter cd) ---
if ! command -v zoxide &>/dev/null; then
    log "Installing Zoxide..."
    curl -fsSL https://raw.githubusercontent.com/ajeetdsouza/zoxide/main/install.sh | bash
else
    log "Zoxide already installed."
fi

# --- FZF ---
if [ ! -d "$HOME/.fzf" ]; then
    log "Installing FZF..."
    git clone --depth 1 https://github.com/junegunn/fzf.git "$HOME/.fzf"
    "$HOME/.fzf/install" --all --no-bash --no-fish
else
    log "FZF already installed."
fi

# --- Carapace (Multi-shell CLI completions) ---
if ! command -v carapace &>/dev/null; then
    log "Installing Carapace ${CARAPACE_VERSION} (${CARAPACE_ARCH})..."
    CARAPACE_TAR="carapace-bin_${CARAPACE_VERSION}_linux_${CARAPACE_ARCH}.tar.gz"
    CARAPACE_URL="https://github.com/carapace-sh/carapace-bin/releases/download/v${CARAPACE_VERSION}/${CARAPACE_TAR}"
    CARAPACE_TMP="$TMP_DIR/carapace"
    mkdir -p "$CARAPACE_TMP"
    curl -fsSL -o "$CARAPACE_TMP/$CARAPACE_TAR" "$CARAPACE_URL"
    tar xzf "$CARAPACE_TMP/$CARAPACE_TAR" -C "$CARAPACE_TMP"
    chmod +x "$CARAPACE_TMP/carapace"
    mv "$CARAPACE_TMP/carapace" "$BIN_DIR/"
else
    log "Carapace already installed."
fi

# --- lnav (Log Viewer) ---
if ! command -v lnav &>/dev/null; then
    log "Installing lnav..."
    curl -fsSL https://packagecloud.io/install/repositories/tstack/lnav/script.rpm.sh | $SUDO bash
    $SUDO dnf install -y lnav
else
    log "lnav already installed."
fi

# --- Zellij (Terminal Multiplexer) ---
if ! command -v zellij &>/dev/null; then
    log "Installing Zellij (${MUSL_ARCH})..."
    ZELLIJ_URL="https://github.com/zellij-org/zellij/releases/latest/download/zellij-${MUSL_ARCH}-unknown-linux-musl.tar.gz"
    ZELLIJ_TMP="$TMP_DIR/zellij"
    mkdir -p "$ZELLIJ_TMP"
    curl -fsSL -o "$ZELLIJ_TMP/zellij.tar.gz" "$ZELLIJ_URL"
    tar xzf "$ZELLIJ_TMP/zellij.tar.gz" -C "$ZELLIJ_TMP"
    chmod +x "$ZELLIJ_TMP/zellij"
    mv "$ZELLIJ_TMP/zellij" "$BIN_DIR/"
else
    log "Zellij already installed."
fi

# --- Ruff (Standalone Rust Python PEP 8 Linter — no Python runtime required) ---
if [ "$INSTALL_PRE_COMMIT" = true ]; then
    if ! command -v ruff &>/dev/null; then
        log "Installing Ruff ${RUFF_VERSION} (${MUSL_ARCH})..."
        RUFF_DIR="ruff-${MUSL_ARCH}-unknown-linux-musl"
        RUFF_TAR="${RUFF_DIR}.tar.gz"
        RUFF_URL="https://github.com/astral-sh/ruff/releases/download/${RUFF_VERSION}/${RUFF_TAR}"

        curl -fsSL -o "$TMP_DIR/$RUFF_TAR" "$RUFF_URL"
        tar xzf "$TMP_DIR/$RUFF_TAR" -C "$TMP_DIR"
        chmod +x "$TMP_DIR/${RUFF_DIR}/ruff"
        mv "$TMP_DIR/${RUFF_DIR}/ruff" "$BIN_DIR/"
    else
        log "Ruff already installed."
    fi
else
    info "Skipping Ruff installation (--no-pre-commit)."
fi

# --- NVM (Node Version Manager) & Node.js ---
export NVM_DIR="$HOME/.nvm"
if [ "$INSTALL_NODE" = true ]; then
    if [ ! -d "$NVM_DIR" ]; then
        log "Installing NVM v${NVM_VERSION}..."
        curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/v${NVM_VERSION}/install.sh" | bash
    else
        log "NVM already installed."
    fi

    # Load NVM for the current session to ensure Node LTS is installed
    if [ -s "$NVM_DIR/nvm.sh" ]; then
        # nvm is not compatible with errexit/nounset/pipefail
        set +euo pipefail
        # shellcheck source=/dev/null
        \. "$NVM_DIR/nvm.sh" --no-use
        if [ $? -ne 0 ]; then
            set -euo pipefail
            error "Failed to load NVM."
        fi
        LTS_VERSION="$(nvm version 'lts/*' 2>/dev/null)"
        if [ -z "$LTS_VERSION" ] || [ "$LTS_VERSION" = "N/A" ]; then
            log "Installing latest Node LTS version..."
            if ! nvm install --lts; then
                set -euo pipefail
                error "Failed to install Node LTS via NVM."
            fi
            nvm alias default 'lts/*' || true
        else
            log "Node LTS already installed ($LTS_VERSION)."
        fi
        if ! nvm use --lts; then
            set -euo pipefail
            error "Failed to activate Node LTS via NVM."
        fi
        set -euo pipefail
    else
        error "Failed to locate/load NVM."
    fi
else
    info "Skipping NVM and Node.js installation (--no-node)."
fi

# --- AI CLIs (Claude Code, Codex & Atlassian Jira MCP) ---
if [ "$INSTALL_AI" = true ]; then
    if ! command -v claude &>/dev/null; then
        log "Installing Claude Code CLI..."
        curl -fsSL https://claude.ai/install.sh | bash
    else
        log "Claude Code CLI already installed."
    fi

    if ! command -v codex &>/dev/null; then
        log "Installing Codex CLI..."
        curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh
    else
        log "Codex CLI already installed."
    fi

    # Install Atlassian Jira MCP
    if [ ! -d "$HOME/.atlassian-dc-mcp" ]; then
        if ! command -v npx &>/dev/null; then
            info "npx not available; skipping Atlassian Jira MCP installation."
        elif [ -z "${JIRA_TOKEN:-}" ]; then
            info "JIRA_TOKEN not set; skipping Atlassian Jira MCP installation."
        else
            log "Installing Atlassian Jira MCP..."
            npx -y @atlassian-dc-mcp/jira setup --non-interactive --host "$JIRA_HOST" --token "$JIRA_TOKEN"
            if command -v claude &>/dev/null; then
                claude mcp add-json atlassian-jira-dc '{"command":"npx","args":["-y","@atlassian-dc-mcp/jira"]}' --scope user
            fi
            if command -v codex &>/dev/null; then
                codex mcp add atlassian-jira-dc -- npx -y @atlassian-dc-mcp/jira
            fi
        fi
    else
        log "Atlassian Jira MCP already installed."
    fi
else
    info "Skipping AI CLI and MCP installations (--no-ai)."
fi

# 4. Dotfiles Configuration
# -----------------------------------------------------------------------------
link_config() {
    local src="$1"
    local dest="$2"

    if [ ! -e "$src" ]; then
        info "Skipping missing source: $src"
        return 0
    fi
    mkdir -p "$(dirname "$dest")"

    if [ -L "$dest" ] && [ "$(readlink "$dest")" = "$src" ]; then
        info "$dest is already linked to $src"
        return 0
    fi

    if [ -L "$dest" ]; then
        rm "$dest"
    elif [ -e "$dest" ]; then
        mv "$dest" "${dest}.bak.$(date +%s)"
    fi

    ln -s "$src" "$dest"
    log "Linked $dest -> $src"
}

render_template_config() {
    local src="$1"
    local dest="$2"
    local user_name="${USER:-$(whoami)}"

    if [ ! -f "$src" ]; then
        info "Skipping missing template: $src"
        return 0
    fi
    mkdir -p "$(dirname "$dest")"

    if [ -L "$dest" ] || [ -d "$dest" ]; then
        mv "$dest" "${dest}.bak.$(date +%s)"
    fi

    if command -v python3 &>/dev/null; then
        python3 - "$src" "$dest" "$HOME" "$user_name" <<'PY'
import sys
src, dest, home, user = sys.argv[1:5]
with open(src, 'r') as f:
    content = f.read()
content = content.replace('{{HOME}}', home).replace('{{USER}}', user)
with open(dest, 'w') as f:
    f.write(content)
PY
    else
        local esc_home esc_user
        esc_home="$(printf '%s\n' "$HOME" | sed 's/[&/\]/\\&/g')"
        esc_user="$(printf '%s\n' "$user_name" | sed 's/[&/\]/\\&/g')"
        sed -e "s/{{HOME}}/${esc_home}/g" -e "s/{{USER}}/${esc_user}/g" "$src" > "$dest"
    fi
    log "Rendered template $dest from $src"
}

# Fonts
FONT_DIR="$HOME/.local/share/fonts"
mkdir -p "$FONT_DIR"
if [ -f "$FONT_DIR/FiraCodeNerdFont-Regular.ttf" ]; then
    log "FiraCode font already installed."
elif [ -f "$DOTFILES_DIR/Fonts/FiraCode.zip" ]; then
    log "Installing FiraCode font..."
    unzip -oq "$DOTFILES_DIR/Fonts/FiraCode.zip" -d "$FONT_DIR"
    if command -v fc-cache &>/dev/null; then
        fc-cache -f "$FONT_DIR"
    fi
else
    info "FiraCode.zip not found in $DOTFILES_DIR/Fonts/, skipping font installation."
fi

log "Setting up dotfiles..."

sync_nvim_treesitter() {
    if ! command -v nvim &>/dev/null; then
        return 0
    fi

    local nvim_data="${XDG_DATA_HOME:-$HOME/.local/share}/nvim"
    local ts_dir="$nvim_data/lazy/nvim-treesitter"
    local site_parsers="$nvim_data/site/parser"
    local migrated=false

    # Migrate away from archived nvim-treesitter master branch (incompatible with Neovim 0.13+).
    # Removing the old checkout avoids dirty-worktree / branch-switch failures in Lazy.
    if [ -d "$ts_dir" ]; then
        local ts_branch=""
        ts_branch="$(git -C "$ts_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
        if [ "$ts_branch" = "master" ] || [ -f "$ts_dir/lua/nvim-treesitter/configs.lua" ]; then
            log "Migrating nvim-treesitter from legacy master branch to main..."
            rm -rf "$ts_dir"
            migrated=true
        fi
    fi

    if [ "$migrated" = true ]; then
        log "Installing nvim-treesitter (main branch) with Lazy..."
        nvim --headless "+Lazy! install nvim-treesitter" +qa \
            || info "Warning: Failed to install nvim-treesitter (offline?)."
    elif [ ! -d "$ts_dir" ]; then
        log "Syncing Neovim plugins with Lazy..."
        nvim --headless "+Lazy! sync" +qa \
            || info "Warning: Failed to sync Neovim plugins (offline?)."
    fi

    if [ ! -f "$ts_dir/lua/nvim-treesitter/install.lua" ] || [ -f "$ts_dir/lua/nvim-treesitter/configs.lua" ]; then
        info "Warning: nvim-treesitter is not on the main branch yet; skipping Treesitter parser build."
        return 0
    fi

    if ! command -v tree-sitter &>/dev/null; then
        info "Warning: tree-sitter CLI not found; skipping Treesitter parser build."
        return 0
    fi

    if [ "$migrated" = true ] || [ ! -f "$site_parsers/bash.so" ]; then
        log "Building core Neovim Treesitter parsers..."
        nvim --headless -c 'lua require("nvim-treesitter").install({ "bash", "c", "diff", "html", "lua", "luadoc", "markdown", "markdown_inline", "query", "vim", "vimdoc" }):wait(300000)' -c 'qa!' \
            || info "Warning: Failed to build Treesitter parsers."
    fi
}

# Neovim Config
if [ "$INSTALL_NVIM" = true ]; then
    if [ ! -d "$HOME/.config/nvim" ]; then
        log "Cloning Kickstart.nvim..."
        git clone https://github.com/nvim-lua/kickstart.nvim.git "$HOME/.config/nvim"
    fi
    if [ -f "$DOTFILES_DIR/nvim/init.lua" ]; then
        link_config "$DOTFILES_DIR/nvim/init.lua" "$HOME/.config/nvim/init.lua"
    fi
    sync_nvim_treesitter
else
    info "Skipping Neovim configuration (--no-nvim)."
fi

# Standard Configs
link_config "$DOTFILES_DIR/bat" "$HOME/.config/bat"
if command -v bat &>/dev/null && [ -d "$DOTFILES_DIR/bat" ]; then
    BAT_CACHE_FILE="${XDG_CACHE_HOME:-$HOME/.cache}/bat/themes.bin"
    if [ ! -f "$BAT_CACHE_FILE" ]; then
        log "Building bat cache..."
        bat cache --build
    fi
fi

link_config "$DOTFILES_DIR/git" "$HOME/.config/git"

# Global Git pre-commit hook (PEP 8 check on staged Python files via Ruff)
if [ "$INSTALL_PRE_COMMIT" = true ]; then
    GIT_HOOKS_DIR="$HOME/.local/share/git-hooks"
    mkdir -p "$GIT_HOOKS_DIR"

    cat > "$GIT_HOOKS_DIR/pre-commit" <<'HOOK_EOF'
#!/usr/bin/env bash
set -euo pipefail

# Ensure user-local binaries (e.g. ruff) are on PATH even in non-login shells
export PATH="$HOME/.local/bin:$PATH"

# 1. Chain any repo-local pre-commit hook so global core.hooksPath never shadows it
GIT_COMMON_DIR="$(git rev-parse --git-common-dir 2>/dev/null || true)"
if [ -n "$GIT_COMMON_DIR" ]; then
    LOCAL_HOOK="$GIT_COMMON_DIR/hooks/pre-commit"
    SELF_REAL="$(realpath "$0" 2>/dev/null || readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
    LOCAL_REAL="$(realpath "$LOCAL_HOOK" 2>/dev/null || readlink -f "$LOCAL_HOOK" 2>/dev/null || printf '%s' "$LOCAL_HOOK")"
    if [ -x "$LOCAL_HOOK" ] && [ "$LOCAL_REAL" != "$SELF_REAL" ]; then
        "$LOCAL_HOOK" "$@" || exit $?
    fi
fi

# 2. Allow opting out per-repo (git config hooks.pep8.enabled false) or per-commit (SKIP_PEP8_HOOK=1)
ENABLED="$(git config --bool --get hooks.pep8.enabled 2>/dev/null || echo "true")"
if [ "$ENABLED" = "false" ] || [ "${SKIP_PEP8_HOOK:-0}" = "1" ]; then
    exit 0
fi

# 3. Collect staged Python files (Added, Copied, Modified, Renamed)
PY_FILES=()
while IFS= read -r -d '' file; do
    case "$file" in
        *.py)
            # Skip symlinks (mode 120000) staged in the index
            mode="$(git ls-files -s -- "$file" | awk 'NR==1 {print $1}')"
            if [ "$mode" != "120000" ]; then
                PY_FILES+=("$file")
            fi
            ;;
    esac
done < <(git diff --cached --name-only --diff-filter=ACMR -z)

if [ "${#PY_FILES[@]}" -eq 0 ]; then
    exit 0
fi

if ! command -v ruff >/dev/null 2>&1; then
    echo "[pre-commit] Warning: 'ruff' not found in PATH; skipping PEP 8 check." >&2
    exit 0
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"

# Detect max-line-length from repo linter configs if present
detect_line_length() {
    local cfg val
    for cfg in "$REPO_ROOT/.flake8" "$REPO_ROOT/setup.cfg" "$REPO_ROOT/tox.ini"; do
        if [ -f "$cfg" ]; then
            val="$(awk -F'=' '
                /^[[:space:]]*(max-line-length|max_line_length)[[:space:]]*=/ {
                    gsub(/[^0-9]/, "", $2)
                    if ($2 != "") { print $2; exit }
                }
            ' "$cfg")"
            if [ -n "$val" ]; then
                printf '%s' "$val"
                return 0
            fi
        fi
    done
    if [ -f "$REPO_ROOT/pyproject.toml" ]; then
        val="$(awk -F'=' '
            /^[[:space:]]*(line-length|max-line-length)[[:space:]]*=/ {
                gsub(/[^0-9]/, "", $2)
                if ($2 != "") { print $2; exit }
            }
        ' "$REPO_ROOT/pyproject.toml")"
        if [ -n "$val" ]; then
            printf '%s' "$val"
            return 0
        fi
    fi
    printf '100'
}

TARGET_VERSION="${PEP8_TARGET_VERSION:-$(git config --get hooks.pep8.targetVersion 2>/dev/null || echo "py38")}"
SELECT="${PEP8_SELECT:-$(git config --get hooks.pep8.select 2>/dev/null || echo "E,W,F")}"
IGNORE="${PEP8_IGNORE:-$(git config --get hooks.pep8.ignore 2>/dev/null || true)}"
LINE_LENGTH="${PEP8_LINE_LENGTH:-$(git config --get hooks.pep8.lineLength 2>/dev/null || detect_line_length)}"

HAS_REPO_RUFF_CONFIG=false
if [ -f "$REPO_ROOT/ruff.toml" ] || [ -f "$REPO_ROOT/.ruff.toml" ] \
    || ([ -f "$REPO_ROOT/pyproject.toml" ] && grep -qE '^[[:space:]]*\[tool\.ruff(\.|\])' "$REPO_ROOT/pyproject.toml"); then
    HAS_REPO_RUFF_CONFIG=true
fi

RUFF_ARGS=(check --quiet --no-cache --output-format concise)
if [ "$HAS_REPO_RUFF_CONFIG" = false ]; then
    RUFF_ARGS+=(
        --isolated
        --preview
        --select "$SELECT"
        --target-version "$TARGET_VERSION"
        --line-length "$LINE_LENGTH"
    )
    if [ -n "$IGNORE" ]; then
        RUFF_ARGS+=(--ignore "$IGNORE")
    fi
fi

# 4. Check the exact staged contents of each Python file (without touching the working tree)
FAILED=0
FAILED_FILES=()
for file in "${PY_FILES[@]}"; do
    if ! git show ":$file" | ruff "${RUFF_ARGS[@]}" --stdin-filename "$file" -; then
        FAILED=1
        FAILED_FILES+=("$file")
    fi
done

if [ "$FAILED" -ne 0 ]; then
    echo "" >&2
    echo "[pre-commit] PEP 8 check failed for ${#FAILED_FILES[@]} staged Python file(s)." >&2
    if [ "$HAS_REPO_RUFF_CONFIG" = false ]; then
        FIX_CMD="ruff check --isolated --preview --select ${SELECT} --target-version ${TARGET_VERSION} --line-length ${LINE_LENGTH}"
        if [ -n "$IGNORE" ]; then
            FIX_CMD+=" --ignore ${IGNORE}"
        fi
        FIX_CMD+=" --fix"
    else
        FIX_CMD="ruff check --fix"
    fi
    printf '[pre-commit] Auto-fix: %s' "$FIX_CMD" >&2
    printf ' %q' "${FAILED_FILES[@]}" >&2
    echo "" >&2
    echo "[pre-commit] Bypass once: git commit --no-verify" >&2
    echo "[pre-commit] Per-repo config: git config hooks.pep8.lineLength <N> | hooks.pep8.ignore <CODES> | hooks.pep8.enabled false" >&2
    exit 1
fi
HOOK_EOF

    chmod +x "$GIT_HOOKS_DIR/pre-commit"
    # Write directly to ~/.gitconfig so we do not dirty the symlinked $DOTFILES_DIR/git/config
    EXISTING_HOOKS_PATH="$(git config --file "$HOME/.gitconfig" --get core.hooksPath 2>/dev/null || true)"
    if [ -n "$EXISTING_HOOKS_PATH" ] && [ "$EXISTING_HOOKS_PATH" != "$GIT_HOOKS_DIR" ]; then
        info "Updating global core.hooksPath in ~/.gitconfig ($EXISTING_HOOKS_PATH -> $GIT_HOOKS_DIR)."
    fi
    git config --file "$HOME/.gitconfig" core.hooksPath "$GIT_HOOKS_DIR"
    log "Configured global Git PEP 8 pre-commit hook at $GIT_HOOKS_DIR/pre-commit."
else
    info "Skipping global Git PEP 8 pre-commit hook setup (--no-pre-commit)."
fi

if command -v zellij &>/dev/null; then
    link_config "$DOTFILES_DIR/zellij" "$HOME/.config/zellij"
else
    info "zellij not installed; skipping zellij config link."
fi

# Gemini / Antigravity CLI configs
if [ -d "$DOTFILES_DIR/gemini" ]; then
    render_template_config "$DOTFILES_DIR/gemini/settings.json" "$HOME/.gemini/antigravity-cli/settings.json"
    render_template_config "$DOTFILES_DIR/gemini/mcp_config.json" "$HOME/.gemini/antigravity-cli/mcp_config.json"
    link_config "$DOTFILES_DIR/gemini/config" "$HOME/.gemini/config"
    link_config "$DOTFILES_DIR/gemini/plugins" "$HOME/.gemini/antigravity-cli/plugins"
fi

# P10k
if [ -f "$DOTFILES_DIR/p10k/.p10k.zsh" ]; then
    link_config "$DOTFILES_DIR/p10k/.p10k.zsh" "$HOME/.p10k.zsh"
fi

# Zsh plugins list (Antidote)
if [ -f "$DOTFILES_DIR/zsh/.zsh_plugins.txt" ]; then
    link_config "$DOTFILES_DIR/zsh/.zsh_plugins.txt" "$HOME/.zsh_plugins.txt"
fi

# ~/.lessfilter for fzf-tab-source directory/file previews (used by bat, git, jq, scp, etc.)
log "Configuring ~/.lessfilter for fzf-tab-source previews..."
cat > "$HOME/.lessfilter" <<'LESSFILTER_EOF'
#!/usr/bin/env sh
p="${1:-}"
if [ -d "$p" ]; then
  if command -v lsd >/dev/null 2>&1; then
    lsd -A --color=always --icon=always --group-directories-first -- "$p"
  else
    ls -la --color=always -- "$p"
  fi
elif [ -f "$p" ]; then
  if command -v bat >/dev/null 2>&1; then
    bat --color=always --style=numbers --line-range=:200 -- "$p"
  else
    head -n 200 -- "$p"
  fi
else
  exit 1
fi
LESSFILTER_EOF
chmod +x "$HOME/.lessfilter"

# 5. Shell Configuration (Zsh + Antidote)
# -----------------------------------------------------------------------------

# Change Shell
CURRENT_USER="$(whoami)"
LOGIN_SHELL="$(getent passwd "$CURRENT_USER" 2>/dev/null | cut -d: -f7 || true)"
CURRENT_SHELL="$(basename "${LOGIN_SHELL:-${SHELL:-}}")"
if [ "$CURRENT_SHELL" != "zsh" ] && command -v zsh &>/dev/null; then
    log "Changing default shell to zsh..."
    # chsh might require password or fail in some containers without PAM
    $SUDO chsh -s "$(command -v zsh)" "$CURRENT_USER" || log "Warning: Failed to change shell. You may need to run 'chsh -s $(command -v zsh)' manually."
fi

# Antidote Plugin Manager
ANTIDOTE_DIR="$HOME/.antidote"
if [ ! -d "$ANTIDOTE_DIR" ]; then
    log "Installing Antidote..."
    git clone --depth=1 https://github.com/mattmc3/antidote.git "$ANTIDOTE_DIR"
else
    log "Antidote already installed."
fi

if [ -f "$ANTIDOTE_DIR/antidote.zsh" ] && [ -f "$HOME/.zsh_plugins.txt" ]; then
    log "Bundling Zsh plugins with Antidote..."
    zsh -c 'source "$HOME/.antidote/antidote.zsh" && antidote bundle < "$HOME/.zsh_plugins.txt" > "$HOME/.zsh_plugins.zsh"' \
        || info "Warning: Failed to bundle Zsh plugins with Antidote."
fi

# Manage a single ordered block in ~/.zshrc to avoid ordering drift across re-runs
update_zshrc_block() {
    local zshrc="$HOME/.zshrc"
    local start_marker="# >>> terminal_config_ol8 managed block >>>"
    local end_marker="# <<< terminal_config_ol8 managed block <<<"
    local block_file="$TMP_DIR/zshrc_block"
    local out_file="$TMP_DIR/zshrc_out"

    [ -f "$zshrc" ] || touch "$zshrc"
    cat > "$block_file"

    if grep -qF "$start_marker" "$zshrc" && grep -qF "$end_marker" "$zshrc"; then
        awk -v start="$start_marker" -v end="$end_marker" -v bf="$block_file" '
            $0 == start {
                print start
                while ((getline line < bf) > 0) print line
                close(bf)
                print end
                in_block = 1
                next
            }
            $0 == end { in_block = 0; next }
            !in_block { print }
        ' "$zshrc" > "$out_file"
    else
        cat "$zshrc" > "$out_file"
        {
            if [ -s "$out_file" ]; then echo ""; fi
            echo "$start_marker"
            cat "$block_file"
            echo "$end_marker"
        } >> "$out_file"
    fi

    cat "$out_file" > "$zshrc"
}

# Ensure Powerlevel10k instant prompt is near the top of ~/.zshrc
ensure_p10k_instant_prompt() {
    local zshrc="$HOME/.zshrc"
    [ -f "$zshrc" ] || touch "$zshrc"
    if grep -q 'p10k-instant-prompt-' "$zshrc"; then
        return 0
    fi
    local out_file="$TMP_DIR/zshrc_p10k_top"
    {
        cat <<'EOF'
# Enable Powerlevel10k instant prompt. Should stay close to the top of ~/.zshrc.
# Initialization code that may require console input (password prompts, [y/n]
# confirmations, etc.) must go above this block; everything else may go below.
if [[ -r "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh" ]]; then
  source "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh"
fi
EOF
        if [ -s "$zshrc" ]; then
            echo ""
            cat "$zshrc"
        fi
    } > "$out_file"
    cat "$out_file" > "$zshrc"
}

ensure_p10k_instant_prompt

log "Updating managed configuration block in ~/.zshrc..."
update_zshrc_block <<'EOF'
export PATH="$HOME/.local/bin:$PATH"
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8

# History settings
HISTFILE="${ZDOTDIR:-$HOME}/.zsh_history"
HISTSIZE=50000
SAVEHIST=50000
setopt APPEND_HISTORY
setopt SHARE_HISTORY
setopt INC_APPEND_HISTORY
setopt EXTENDED_HISTORY
setopt BANG_HIST
setopt HIST_EXPIRE_DUPS_FIRST
setopt HIST_IGNORE_DUPS
setopt HIST_IGNORE_ALL_DUPS
setopt HIST_FIND_NO_DUPS
setopt HIST_IGNORE_SPACE
setopt HIST_SAVE_NO_DUPS
setopt HIST_REDUCE_BLANKS
setopt HIST_VERIFY

# Shell options & keybindings
unsetopt BEEP
setopt AUTO_CD
setopt GLOB_DOTS
setopt NOMATCH
setopt MENU_COMPLETE
setopt EXTENDED_GLOB
setopt INTERACTIVE_COMMENTS
autoload -Uz colors && colors
zle_highlight=('paste:none')
bindkey '^H' backward-kill-word

# NVM
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
[ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"

# Completion system (zsh-completions on fpath before compinit; compinit must run before fzf-tab)
for _zc_dir in \
  "${ANTIDOTE_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/antidote}/github.com/zsh-users/zsh-completions/src"; do
  if [[ -n "$_zc_dir" && -d "$_zc_dir" ]]; then
    typeset -TUx FPATH fpath
    fpath=("$_zc_dir" $fpath)
  fi
done
unset _zc_dir
autoload -Uz compinit
zmodload zsh/complist
zstyle ':completion:*' menu yes select
zstyle ':completion:*' matcher-list '' 'm:{a-zA-Z}={A-Za-z}' 'r:|=*' 'l:|=* r:|=*'
_comp_options+=(globdots)
() {
  local zcd="${ZDOTDIR:-$HOME}/.zcompdump"
  local zplug="${ZDOTDIR:-$HOME}/.zsh_plugins.zsh"
  local -a stale=("$zcd"(N.mh+24))
  if [[ ! -f "$zcd" ]] || (( $#stale )) || [[ -f "$zplug" && "$zplug" -nt "$zcd" ]]; then
    compinit
  else
    compinit -C
  fi
}
bindkey -M menuselect '?' history-incremental-search-forward
bindkey -M menuselect '/' history-incremental-search-backward

# Antidote Plugin Manager (loads ~/.zsh_plugins.txt -> ~/.zsh_plugins.zsh)
if [[ -f "${ZDOTDIR:-$HOME}/.antidote/antidote.zsh" ]]; then
  source "${ZDOTDIR:-$HOME}/.antidote/antidote.zsh"
  antidote load
fi

# Carapace completions (fallback-only: registers only for commands without a native Zsh completion)
if command -v carapace &>/dev/null; then
  export CARAPACE_BRIDGES='zsh,fish,bash,inshellisense'
  () {
    local init_script="$(carapace _carapace zsh)"
    local def_part="${init_script%compdef _carapace_completer *}"
    local cmds_line="${init_script##*compdef _carapace_completer }"
    eval "$def_part"
    local -a fallback_cmds=()
    local cmd
    for cmd in ${=cmds_line}; do
      (( $+_comps[$cmd] )) || fallback_cmds+=("$cmd")
    done
    (( $#fallback_cmds )) && compdef _carapace_completer "${fallback_cmds[@]}"
  }
fi

# History substring search keybindings (Up/Down arrows)
bindkey '^[[A' history-substring-search-up
bindkey '^[[B' history-substring-search-down
[[ -n "${terminfo[kcuu1]:-}" ]] && bindkey "${terminfo[kcuu1]}" history-substring-search-up
[[ -n "${terminfo[kcud1]:-}" ]] && bindkey "${terminfo[kcud1]}" history-substring-search-down

# FZF & fzf-tab preview configuration
export FZF_CTRL_T_OPTS="--preview 'if [ -d {} ]; then lsd -A --color=always --icon=always --group-directories-first -- {}; else bat --color=always --style=numbers --line-range=:200 -- {}; fi'"
export FZF_ALT_C_OPTS="--preview 'lsd -A --color=always --icon=always --group-directories-first -- {}'"

# Override fzf-tab-source's catch-all preview to use flat lsd for dirs and bat for files
zstyle ':fzf-tab:complete:*' fzf-preview '# ftb-file-preview
local p=$realpath
[[ -e $p ]] || p=${realpath#-*=}
if [[ -d $p ]]; then
  lsd -A --color=always --icon=always --group-directories-first -- "$p"
elif [[ -f $p ]]; then
  bat --color=always --style=numbers --line-range=:200 -- "$p"
fi'

# Hide empty preview windows on command flags/options while keeping file/dir and fzf-tab-source tool previews
ftb-fzf-smart() {
  local nul=$'\0'
  local hide_preview=0

  if [[ $fzf_preview == '# ftb-file-preview'* ]]; then
    # Catch-all preview: hide unless at least one candidate is a file or directory
    (( ! ${_ftb_compcap[(I)*${nul}realdir${nul}*]} )) && hide_preview=1
  elif [[ $_ftb_curcontext != *:options ]] && (( $#_ftb_compcap > 0 )); then
    # Tool-specific fzf-tab-source preview: still hide when completing pure -flags
    local entry all_flags=1
    for entry in "${_ftb_compcap[@]}"; do
      if [[ $entry != *${nul}word${nul}-* ]]; then
        all_flags=0
        break
      fi
    done
    (( all_flags )) && hide_preview=1
  fi

  if (( hide_preview )); then
    local -a args=()
    local arg skip=0
    for arg in "$@"; do
      if (( skip )); then
        skip=0
        continue
      fi
      case "$arg" in
        --preview=*|--preview-window=*) continue ;;
        --preview|--preview-window) skip=1; continue ;;
        *) args+=("$arg") ;;
      esac
    done
    command fzf "${args[@]}"
  else
    command fzf "$@"
  fi
}
zstyle ':fzf-tab:*' fzf-command ftb-fzf-smart

# Aliases
alias clr="clear"
alias ls="lsd --group-directories-first -A"
alias ll="lsd -lA --group-directories-first --git"
alias lt="lsd -l --group-directories-first --tree --depth=2 --git"
alias gs="git status"
alias gcam="git commit -am"
alias gcm="git commit -m"
alias gpull="git pull"
alias gpush="git push"
alias gsw="git switch"
alias gst="git stash -m"
alias gstl="git stash list"
alias gsta="git stash apply"
alias gb="git branch"
alias gbr="git branch -r"
alias glog="git log --oneline --graph"

# Powerlevel10k config
[[ ! -f ~/.p10k.zsh ]] || source ~/.p10k.zsh

# Machine-specific / private overrides (e.g. work aliases)
[[ ! -f ~/.zshrc.local ]] || source ~/.zshrc.local

# Zoxide (must run at the very end after completion setup)
command -v zoxide &>/dev/null && eval "$(zoxide init zsh --cmd cd)"
EOF

log "Setup complete! Please restart your shell or run 'zsh'."
