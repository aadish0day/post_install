#!/usr/bin/env bash
set -euo pipefail

# Caido CLI: lightweight web security proxy (https://caido.io)
# Kali ships caido-cli in its repos: that is the supported, signed path.
# The direct-download fallback has no published checksum and is opt-in only.
# Everything is exposed through a user-owned launcher in ~/.local/bin.

# shellcheck source=kali/apps/web/_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
web_init
CAIDO_DIR="$TOOL_BASE/caido"
CAIDO_BIN="$CAIDO_DIR/bin/caido-cli"

echo "=== Installing Caido CLI on Kali Linux ==="

if apt_has_candidate caido-cli; then
    apt_install caido-cli
    CLI_PATH="$(command -v caido-cli)"
else
    if [ "${CAIDO_ALLOW_UNVERIFIED:-0}" != 1 ]; then
        error "caido-cli is not available from your apt repositories (is this Kali?)."
        error "Refusing to download an unverified binary. Set CAIDO_ALLOW_UNVERIFIED=1 to override."
        exit 1
    fi

    case "$(uname -m)" in
    x86_64 | amd64) ARCH="x86_64" ;;
    aarch64 | arm64) ARCH="aarch64" ;;
    *)
        error "Unsupported architecture: $(uname -m)"
        exit 1
        ;;
    esac
    apt_install curl tar jq

    warn "Downloading Caido CLI without checksum verification (CAIDO_ALLOW_UNVERIFIED=1)."
    RELEASE_JSON="$(curl -fsSL "https://caido.download/releases/latest")" || {
        error "Could not reach caido.download."
        exit 1
    }
    DOWNLOAD_URL="$(echo "$RELEASE_JSON" | jq -r --arg arch "$ARCH" '.links[] | select(.os=="linux" and .arch==$arch and .kind=="cli") | .link')"
    if [[ -z "$DOWNLOAD_URL" || "$DOWNLOAD_URL" == "null" ]]; then
        error "Could not resolve a download URL for linux-$ARCH."
        exit 1
    fi

    TEMP_DIR="$(mktemp -d /tmp/caido_install_XXXXXX)"
    trap 'rm -rf "$TEMP_DIR"' EXIT
    curl -fsSL -o "$TEMP_DIR/caido.tar.gz" "$DOWNLOAD_URL"
    tar -xzf "$TEMP_DIR/caido.tar.gz" -C "$TEMP_DIR"
    EXTRACTED_BIN="$(find "$TEMP_DIR" -type f -name 'caido-cli' | head -n 1)"
    [ -n "$EXTRACTED_BIN" ] || {
        error "caido-cli binary not found in archive."
        exit 1
    }
    run_as_target mkdir -p "$CAIDO_DIR/bin"
    run_as_target install -m 0755 "$EXTRACTED_BIN" "$CAIDO_BIN"
    CLI_PATH="$CAIDO_BIN"
fi

remove_legacy_wrapper caido
remove_legacy_wrapper caido-cli
install_user_wrapper caido <<WRAP
#!/usr/bin/env bash
exec "$CLI_PATH" "\$@"
WRAP
run_as_target ln -sf "$USER_BIN/caido" "$USER_BIN/caido-cli"
path_hint

log "Caido CLI installation complete! Run: caido --listen 127.0.0.1:8080  then open http://127.0.0.1:8080"
