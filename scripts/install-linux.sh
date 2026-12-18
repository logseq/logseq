#!/bin/bash

# Logseq Linux Installer Script
# This script installs Logseq on Linux systems
# Usage: ./install-linux.sh [version]

set -e  # Exit on any error

# Default values
DEFAULT_VERSION="latest"
INSTALL_DIR="/opt/logseq"
BIN_DIR="/usr/local/bin"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Helper functions
log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

show_help() {
    cat << HELP
Logseq Linux Installer

This script installs Logseq on Linux systems.

USAGE:
    $0 [VERSION] [OPTIONS]
    $0 uninstall

COMMANDS:
    install (default)   Install Logseq
    uninstall           Removes Logseq installation (keeps user data)

ARGUMENTS:
    VERSION    Version to install (latest, nightly, or a tag such as 0.10.14). Default: latest

OPTIONS:
    --help, -h          Show this help message
    --prefix DIR        Installation prefix (default: /opt/logseq)
    --user              Install for current user only
    --no-desktop        Skip desktop integration
    --verbose, -v       Verbose output

EXAMPLES:
    $0                    # Install latest version
    $0 0.10.14           # Install specific version
    $0 --user            # Install for current user
    $0 --prefix ~/.local/share/logseq  # Custom install location

For more information, visit: https://github.com/logseq/logseq
HELP
}

uninstall() {
    log_info "Searching for Logseq installations..."

    local user_removed=false
    local system_removed=false

    # User installation paths
    local -a user_paths=(
        "$HOME/.local/share/logseq"
        "$HOME/.local/bin/logseq"
        "$HOME/.local/share/applications/logseq.desktop"
        "$HOME/.local/share/icons/hicolor/512x512/apps/logseq.png"
    )

    # System installation paths
    local -a system_paths=(
        "/opt/logseq"
        "/usr/local/bin/logseq"
        "/usr/share/applications/logseq.desktop"
        "/usr/share/icons/hicolor/512x512/apps/logseq.png"
    )

    # Remove user installation
    log_info "Checking user installation..."
    for path in "${user_paths[@]}"; do
        if [[ -e "$path" ]] || [[ -L "$path" ]]; then
            log_info "Removing: $path"
            rm -rf "$path"
            user_removed=true
        fi
    done

    # Remove system installation
    log_info "Checking system-wide installation..."
    for path in "${system_paths[@]}"; do
        if [[ -e "$path" ]] || [[ -L "$path" ]]; then
            if [[ "$EUID" -ne 0 ]]; then
                log_warn "System-wide installation found at $path, but root privileges required"
                log_warn "Run with sudo to uninstall system-wide installation"
            else
                log_info "Removing: $path"
                rm -rf "$path"
                system_removed=true
            fi
        fi
    done

    # Update desktop databases
    if [[ "$user_removed" == true ]] && [[ -d "$HOME/.local/share/applications" ]]; then
        update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
    fi

    if [[ "$system_removed" == true ]]; then
        update-desktop-database /usr/share/applications 2>/dev/null || true
    fi

    # Final status message
    if [[ "$user_removed" == true ]] || [[ "$system_removed" == true ]]; then
        log_info "Logseq has been uninstalled successfully!"
    else
        log_warn "No Logseq installation found in default locations"
    fi
}

# Parse command line arguments
VERSION="$DEFAULT_VERSION"
USER_INSTALL=false
SKIP_DESKTOP=false
VERBOSE=false

while [[ $# -gt 0 ]]; do
    case $1 in
        --help|-h)
            show_help
            exit 0
            ;;
        --prefix)
            INSTALL_DIR="${2:?--prefix requires a directory}"
            shift 2
            ;;
        --user)
            USER_INSTALL=true
            shift
            ;;
        --no-desktop)
            SKIP_DESKTOP=true
            shift
            ;;
        --verbose|-v)
            VERBOSE=true
            shift
            ;;
        uninstall)
            uninstall
            exit 0
            ;;
        -*)
            log_error "Unknown option: $1"
            show_help
            exit 1
            ;;
        *)
            VERSION="$1"
            shift
            ;;
    esac
done

# Set installation paths based on user/system install
if [[ "$USER_INSTALL" == true ]]; then
    INSTALL_DIR="${INSTALL_DIR/#\/opt\/logseq/$HOME/.local/share/logseq}"
    BIN_DIR="$HOME/.local/bin"
    mkdir -p "$BIN_DIR"

    # Add local bin to PATH if not already there
    if ! echo "$PATH" | grep -q "$HOME/.local/bin"; then
        log_info "Adding $HOME/.local/bin to PATH..."
        export PATH="$HOME/.local/bin:$PATH"
        echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
    fi
fi

log_info "Installing Logseq $VERSION to $INSTALL_DIR"

# Check if running as root for system-wide installation
if [[ "$USER_INSTALL" == false && $EUID -ne 0 ]]; then
    log_warn "System-wide installation requires root privileges"
    log_warn "Run with sudo or use --user for user-specific installation"
    exit 1
fi

# Release names changed from x64 to x86_64 after 0.x.
ARCH=$(uname -m)
case "$ARCH" in
    x86_64|x64)
        ARCH_PATTERN='(x86_64|x64)'
        ARCH=x86_64
        if [[ "$VERSION" == 0.* ]]; then ARCH=x64; fi
        ;;
    aarch64|arm64)
        ARCH_PATTERN=arm64
        ARCH=arm64
        ;;
    *)
        log_error "Unsupported architecture: $ARCH"
        exit 1
        ;;
esac

if [[ "$VERSION" == latest || "$VERSION" == nightly ]]; then
    API_URL="https://api.github.com/repos/logseq/logseq/releases/latest"
    if [[ "$VERSION" == nightly ]]; then
        API_URL="https://api.github.com/repos/logseq/logseq/releases/tags/nightly"
    fi
    log_info "Fetching $VERSION release information..."
    if ! RELEASE_INFO=$(curl -fsSL "$API_URL"); then
        log_error "Failed to fetch $VERSION release information"
        exit 1
    fi
    DOWNLOAD_URL=$(grep -Eo '"browser_download_url":[[:space:]]*"[^"]*/Logseq-linux-'"$ARCH_PATTERN"'-[^"]+\.zip"' <<< "$RELEASE_INFO" | head -1 | cut -d'"' -f4)
    if [[ -z "$DOWNLOAD_URL" ]]; then
        log_error "Could not find a Linux ZIP for $VERSION ($ARCH)"
        exit 1
    fi
else
    DOWNLOAD_URL="https://github.com/logseq/logseq/releases/download/${VERSION}/Logseq-linux-${ARCH}-${VERSION}.zip"
fi

# Stage on the destination filesystem. Keep other files in a custom prefix untouched.
mkdir -p "$INSTALL_DIR"
INSTALL_DIR=$(realpath -- "$INSTALL_DIR")
APP_DIR="$INSTALL_DIR/logseq-desktop"
if [[ -L "$APP_DIR" || ( -e "$APP_DIR" && ! -f "$APP_DIR/.logseq-installed" ) ]]; then
    log_error "Refusing to replace an unmanaged path: $APP_DIR"
    exit 1
fi
TEMP_DIR=$(mktemp -d "$INSTALL_DIR/.logseq.XXXXXXXX")
cleanup() {
    if [[ -d "$TEMP_DIR/previous" && ! -e "$APP_DIR" ]]; then
        mv "$TEMP_DIR/previous" "$APP_DIR" || return 1
    fi
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT
if [[ "$VERBOSE" == true ]]; then
    log_info "Using temporary directory: $TEMP_DIR"
fi
cd "$TEMP_DIR"

log_info "Download URL: $DOWNLOAD_URL"

# Download Logseq
log_info "Downloading Logseq..."
if ! wget -q --show-progress -O logseq.zip "$DOWNLOAD_URL"; then
    log_error "Failed to download Logseq $VERSION"
    log_error "Please check if version $VERSION exists on GitHub releases"
    exit 1
fi

# Extract archive
log_info "Extracting archive..."
unzip -q logseq.zip -d extracted
EXTRACTED_DIR=extracted
for dir in extracted/Logseq-linux-*; do
    if [[ -d "$dir" ]]; then
        EXTRACTED_DIR="$dir"
        break
    fi
done

if [[ -f "$EXTRACTED_DIR/logseq" ]]; then
    LOGSEQ_BIN=logseq
elif [[ -f "$EXTRACTED_DIR/Logseq" ]]; then
    LOGSEQ_BIN=Logseq
else
    log_error "Could not find the Logseq executable in the archive"
    exit 1
fi

chmod +x "$EXTRACTED_DIR/$LOGSEQ_BIN"
if [[ "$USER_INSTALL" == false && -f "$EXTRACTED_DIR/chrome-sandbox" ]]; then
    log_info "Setting sandbox permissions..."
    chown root:root "$EXTRACTED_DIR/chrome-sandbox"
    chmod 4755 "$EXTRACTED_DIR/chrome-sandbox"
fi

# Electron prefers app.asar over app/. Replace the entire payload on version changes.
log_info "Installing files..."
touch "$EXTRACTED_DIR/.logseq-installed"
if [[ -d "$APP_DIR" ]]; then
    mv "$APP_DIR" "$TEMP_DIR/previous"
fi
mv -T "$EXTRACTED_DIR" "$APP_DIR"
if ! ln -sfT "$APP_DIR/$LOGSEQ_BIN" "$BIN_DIR/logseq"; then
    mv "$APP_DIR" "$TEMP_DIR/failed"
    exit 1
fi

if [[ "$USER_INSTALL" == true && -r /proc/sys/kernel/apparmor_restrict_unprivileged_userns &&
      $(</proc/sys/kernel/apparmor_restrict_unprivileged_userns) == 1 ]]; then
    log_warn "AppArmor restricts user namespaces. Ask your administrator for a profile allowing Logseq to use them or install system-wide."
fi

# Desktop integration
if [[ "$SKIP_DESKTOP" == false ]]; then
    log_info "Creating desktop integration..."

    DESKTOP_FILE="/usr/share/applications/logseq.desktop"
    if [[ "$USER_INSTALL" == true ]]; then
        mkdir -p ~/.local/share/applications/
        DESKTOP_FILE="$HOME/.local/share/applications/logseq.desktop"
    fi

    # Copy icon to standard location
    if [[ "$USER_INSTALL" == true ]]; then
        ICON_DIR="$HOME/.local/share/icons/hicolor/512x512/apps"
    else
        ICON_DIR="/usr/share/icons/hicolor/512x512/apps"
    fi

    # Ensure the directory exists regardless of install type
    mkdir -p "$ICON_DIR"

    # Create desktop file
    cat > "$DESKTOP_FILE" << DESKTOP_EOF
[Desktop Entry]
Version=1.0
Name=Logseq
Comment=Logseq - A privacy-first, open-source platform for knowledge management and collaboration
Exec="$BIN_DIR/logseq" %U
Icon=$ICON_DIR/logseq.png
Terminal=false
Type=Application
Categories=Office;Productivity;Utility;TextEditor;
MimeType=application/x-logseq;
StartupWMClass=Logseq
DESKTOP_EOF

    # Make desktop file executable
    chmod +x "$DESKTOP_FILE"

    # 1. Find and copy the icon (try current paths first, then fallbacks)
    if [[ -f "$APP_DIR/resources/app/icons/logseq.png" ]]; then
        cp "$APP_DIR/resources/app/icons/logseq.png" "$ICON_DIR/logseq.png"
    elif [[ -f "$APP_DIR/resources/app.asar.unpacked/dist/icon.png" ]]; then
        cp "$APP_DIR/resources/app.asar.unpacked/dist/icon.png" "$ICON_DIR/logseq.png"
    elif [[ -f "$APP_DIR/resources/app/icon.png" ]]; then
        cp "$APP_DIR/resources/app/icon.png" "$ICON_DIR/logseq.png"
    elif [[ -f "$APP_DIR/logseq.png" ]]; then
        cp "$APP_DIR/logseq.png" "$ICON_DIR/logseq.png"
    fi

    # 2. Update desktop file to use purely the icon name for system-wide installs
    if [[ "$USER_INSTALL" == false ]]; then
        sed -i "s|Icon=$ICON_DIR/logseq.png|Icon=logseq|" "$DESKTOP_FILE"
    fi

    # Update desktop database
    if [[ "$USER_INSTALL" == false ]]; then
        update-desktop-database /usr/share/applications/ 2>/dev/null || true
    else
        update-desktop-database ~/.local/share/applications/ 2>/dev/null || true
    fi
fi

# Report the version from the downloaded asset without launching Electron.
if command -v logseq >/dev/null 2>&1; then
    INSTALLED_VERSION=${DOWNLOAD_URL#*/Logseq-linux-*-}
    INSTALLED_VERSION=${INSTALLED_VERSION%.zip}
    INSTALLED_VERSION=${INSTALLED_VERSION//%2B/+}

    log_info "Logseq installed successfully!"
    log_info "Version: $INSTALLED_VERSION"
    log_info "Location: $APP_DIR"
    log_info "Command: logseq"

    if [[ "$SKIP_DESKTOP" == false ]]; then
        log_info "Desktop integration: Enabled"
        log_info "You can find Logseq in your applications menu"
    fi
else
    log_error "Installation completed but 'logseq' command not found in PATH"
    log_info "You may need to restart your terminal or add $BIN_DIR to your PATH"
fi

log_info "Installation completed successfully!"
