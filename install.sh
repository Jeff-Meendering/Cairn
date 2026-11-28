#!/bin/sh
# Cairn installer - downloads the latest release binary for your platform
set -e

REPO="Jeff-Meendering/Cairn"
INSTALL_DIR="${CAIRN_INSTALL_DIR:-/usr/local/bin}"

# Detect platform
OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"

case "$OS" in
  linux)  OS="linux" ;;
  darwin) OS="macos" ;;
  *)
    echo "Error: Unsupported operating system: $OS"
    echo "Cairn supports Linux and macOS. For Windows, download from GitHub releases."
    exit 1
    ;;
esac

case "$ARCH" in
  x86_64|amd64)  ARCH="x86_64" ;;
  aarch64|arm64) ARCH="aarch64" ;;
  *)
    echo "Error: Unsupported architecture: $ARCH"
    exit 1
    ;;
esac

PLATFORM="${ARCH}-${OS}"
BINARY_NAME="cairn"

echo "Installing Cairn for ${PLATFORM}..."

# Get latest release URL
RELEASE_URL="https://github.com/${REPO}/releases/latest/download/cairn-${PLATFORM}.tar.gz"

# Create temp directory
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Download
echo "Downloading from ${RELEASE_URL}..."
if command -v curl >/dev/null 2>&1; then
  curl -fsSL "$RELEASE_URL" -o "$TMP_DIR/cairn.tar.gz" || {
    # Try without .tar.gz (plain binary)
    curl -fsSL "https://github.com/${REPO}/releases/latest/download/cairn-${PLATFORM}" -o "$TMP_DIR/cairn" || {
      echo "Error: Failed to download Cairn."
      echo "Check https://github.com/${REPO}/releases for available downloads."
      exit 1
    }
    chmod +x "$TMP_DIR/cairn"
    DOWNLOADED_BINARY="$TMP_DIR/cairn"
  }
elif command -v wget >/dev/null 2>&1; then
  wget -q "$RELEASE_URL" -O "$TMP_DIR/cairn.tar.gz" || {
    wget -q "https://github.com/${REPO}/releases/latest/download/cairn-${PLATFORM}" -O "$TMP_DIR/cairn" || {
      echo "Error: Failed to download Cairn."
      exit 1
    }
    chmod +x "$TMP_DIR/cairn"
    DOWNLOADED_BINARY="$TMP_DIR/cairn"
  }
else
  echo "Error: curl or wget is required to install Cairn."
  exit 1
fi

# Extract if tarball
if [ -z "$DOWNLOADED_BINARY" ] && [ -f "$TMP_DIR/cairn.tar.gz" ]; then
  tar -xzf "$TMP_DIR/cairn.tar.gz" -C "$TMP_DIR"
  DOWNLOADED_BINARY="$TMP_DIR/cairn"
  if [ ! -f "$DOWNLOADED_BINARY" ]; then
    # Try finding it in a subdirectory
    DOWNLOADED_BINARY="$(find "$TMP_DIR" -name cairn -type f | head -1)"
  fi
  chmod +x "$DOWNLOADED_BINARY"
fi

if [ ! -f "$DOWNLOADED_BINARY" ]; then
  echo "Error: Could not find cairn binary after download."
  exit 1
fi

# Install
if [ -w "$INSTALL_DIR" ]; then
  mv "$DOWNLOADED_BINARY" "$INSTALL_DIR/$BINARY_NAME"
else
  echo "Installing to $INSTALL_DIR (requires sudo)..."
  sudo mv "$DOWNLOADED_BINARY" "$INSTALL_DIR/$BINARY_NAME"
fi

echo ""
echo "  Cairn installed successfully!"
echo ""
echo "  Location: $INSTALL_DIR/$BINARY_NAME"
echo "  Version:  $("$INSTALL_DIR/$BINARY_NAME" --version 2>/dev/null || echo 'installed')"
echo ""
echo "  Get started:"
echo "    cairn new site my-site"
echo "    cd my-site"
echo "    cairn serve         Preview with live reload"
echo "    cairn build         Build to public/"
echo ""
