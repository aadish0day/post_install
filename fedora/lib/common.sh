#!/usr/bin/env bash
# ============================================================================
# Shared helpers for fedora/ scripts.
#   source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
#
# Environment:
#   SIMULATE=1    resolve packages with `dnf install --assumeno` and only
#                 HEAD-check large downloads (repo setup still runs for real)
#   GITHUB_TOKEN  optional, avoids GitHub API rate limits
# ============================================================================

[ -n "${_POST_INSTALL_FEDORA_LIB:-}" ] && return 0
_POST_INSTALL_FEDORA_LIB=1

COMMON_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/lib/common.sh"
if [ -f "$COMMON_LIB" ]; then
    # shellcheck source=lib/common.sh
    source "$COMMON_LIB"
fi

SIMULATE="${SIMULATE:-0}"
# shellcheck disable=SC2034 # used by scripts that source this file
FEDORA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fedora_release() {
    rpm -E %fedora
}

is_dnf5() {
    command -v dnf5 &>/dev/null
}

# ----------------------------------------------------------------------------
# Packages
# ----------------------------------------------------------------------------

# dnf_install [--strict] [--allowerasing ...] PKG...
# Installs what is available and reports anything dnf could not find.
# --strict turns unavailable packages into an error.
dnf_install() {
    local extra=() strict=0
    while [ $# -gt 0 ] && [[ "$1" == --* ]]; do
        if [ "$1" = "--strict" ]; then
            strict=1
        else
            extra+=("$1")
        fi
        shift
    done
    [ $# -eq 0 ] && return 0

    local out rc=0 skipped
    out="$(mktemp)"

    if is_simulate; then
        log "[simulate] dnf install ${*}"
        if ! command -v dnf &>/dev/null; then
            rm -f "$out"
            return 0
        fi
        $SUDO dnf install --assumeno --skip-unavailable "${extra[@]}" "$@" >"$out" 2>&1 || rc=$?
        if grep -qE "Failed to resolve the transaction|^Problem|conflicting requests|nothing provides" "$out"; then
            cat "$out" >&2
            rm -f "$out"
            err "dnf could not resolve the transaction"
            return 1
        fi
        # --assumeno exits 1 after a successful resolve ("Operation aborted")
        if [ "$rc" -ne 0 ] && ! grep -qE "Operation aborted|Nothing to do" "$out"; then
            cat "$out" >&2
            rm -f "$out"
            return "$rc"
        fi
        grep -E "^ Installing:|^ Upgrading:|^ Replacing:|^ Removing:|Nothing to do" "$out" | sed 's/^/    /' || true
    else
        log "dnf install ${*}"
        $SUDO dnf install -y --skip-unavailable "${extra[@]}" "$@" 2>&1 | tee "$out" || rc=$?
        if [ "$rc" -ne 0 ]; then
            rm -f "$out"
            err "dnf install failed (exit $rc)"
            return "$rc"
        fi
    fi

    skipped="$(grep -oE "No match for argument: [^ ]+" "$out" | awk '{print $NF}' | tr '\n' ' ' || true)"
    rm -f "$out"
    if [ -n "$skipped" ]; then
        if [ "$strict" -eq 1 ]; then
            err "Required packages not available: $skipped"
            return 1
        fi
        warn "Not available in enabled repos, skipped: $skipped"
    fi
    return 0
}

# install_rpm_url URL  (dnf resolves the rpm's dependencies)
install_rpm_url() {
    local url="$1"
    if is_simulate; then
        if ! url_check "$url"; then
            warn "RPM URL not reachable: $url"
            return 1
        fi
        log "[simulate] would install rpm $url"
        return 0
    fi
    local tmp
    tmp="$(mktemp -d)"
    log "Downloading $url"
    if ! curl -fSL --retry 3 -o "$tmp/package.rpm" "$url"; then
        warn "Failed to download rpm $url"
        rm -rf "$tmp"
        return 1
    fi
    $SUDO dnf install -y "$tmp/package.rpm" || {
        warn "Failed to install rpm $url"
        rm -rf "$tmp"
        return 1
    }
    rm -rf "$tmp"
}

# url_check URL  (returns 0 if reachable, 1 if unreachable)
url_check() {
    if curl -fsSIL --retry 2 --connect-timeout 15 -o /dev/null "$1" 2>/dev/null; then
        log "Reachable: $1"
        return 0
    elif curl -fsSL -r 0-50 --retry 2 --connect-timeout 15 -o /dev/null "$1" 2>/dev/null; then
        log "Reachable: $1"
        return 0
    else
        warn "URL not reachable: $1"
        return 1
    fi
}

# ----------------------------------------------------------------------------
# Repositories
# ----------------------------------------------------------------------------

# add_repo_file URL [NAME]  (dnf5 dropped `config-manager --add-repo`)
add_repo_file() {
    local url="$1" name="${2:-$(basename "$1")}"
    [[ "$name" == *.repo ]] || name="$name.repo"
    if [ -f "/etc/yum.repos.d/$name" ]; then
        log "Repo $name already present"
        return 0
    fi
    if is_simulate; then
        log "[simulate] would add repo $name from $url"
        return 0
    fi
    log "Adding repo $name from $url"
    curl -fsSL --retry 3 "$url" | $SUDO tee "/etc/yum.repos.d/$name" >/dev/null
}

# write_repo NAME CONTENT
write_repo() {
    if is_simulate; then
        log "[simulate] would write /etc/yum.repos.d/$1.repo"
        return 0
    fi
    printf '%s\n' "$2" | $SUDO tee "/etc/yum.repos.d/$1.repo" >/dev/null
    log "Wrote /etc/yum.repos.d/$1.repo"
}

ensure_dnf_plugins() {
    rpm -q dnf5-plugins &>/dev/null || rpm -q dnf-plugins-core &>/dev/null ||
        $SUDO dnf install -y dnf5-plugins
}

# copr_enable OWNER/PROJECT
copr_enable() {
    ensure_dnf_plugins || warn "Could not verify/install dnf plugins"
    if dnf repolist 2>/dev/null | grep -q "copr:copr.fedorainfracloud.org:${1/\//:}"; then
        log "COPR $1 already enabled"
        return 0
    fi
    log "Enabling COPR $1"
    if ! $SUDO dnf copr enable -y "$1"; then
        warn "Could not enable COPR $1 (may not be available for Fedora $(fedora_release))"
        return 1
    fi
}

rpmfusion_enable() {
    if is_simulate; then
        log "[simulate] would enable RPM Fusion free + nonfree"
        return 0
    fi
    if rpm -q rpmfusion-free-release rpmfusion-nonfree-release &>/dev/null; then
        log "RPM Fusion already enabled"
        return 0
    fi
    local rel
    rel="$(fedora_release)"
    log "Enabling RPM Fusion free + nonfree"
    $SUDO dnf install -y \
        "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${rel}.noarch.rpm" \
        "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${rel}.noarch.rpm"
}

rpmfusion_tainted_enable() {
    rpmfusion_enable
    if is_simulate; then
        log "[simulate] would enable RPM Fusion nonfree-tainted"
        return 0
    fi
    if rpm -q rpmfusion-nonfree-release-tainted &>/dev/null; then
        log "RPM Fusion nonfree-tainted already enabled"
        return 0
    fi
    log "Enabling RPM Fusion nonfree-tainted..."
    if ! dnf_install rpmfusion-nonfree-release-tainted 2>/dev/null; then
        if command -v dnf5 &>/dev/null; then
            $SUDO dnf config-manager setopt rpmfusion-nonfree-tainted.enabled=1 2>/dev/null || true
        else
            $SUDO dnf config-manager --enable rpmfusion-nonfree-tainted 2>/dev/null || true
        fi
    fi
}

# swap_ffmpeg  Replace Fedora's codec-limited ffmpeg-free with RPM Fusion ffmpeg
swap_ffmpeg() {
    rpmfusion_enable
    if rpm -q ffmpeg &>/dev/null; then
        log "RPM Fusion ffmpeg already installed"
    elif rpm -q ffmpeg-free &>/dev/null; then
        log "Swapping ffmpeg-free for RPM Fusion ffmpeg..."
        if is_simulate; then
            log "[simulate] would run: dnf swap ffmpeg-free ffmpeg --allowerasing"
        else
            $SUDO dnf swap -y ffmpeg-free ffmpeg --allowerasing
        fi
    else
        dnf_install --allowerasing ffmpeg
    fi
}

terra_enable() {
    if rpm -q terra-release &>/dev/null || [ -f /etc/yum.repos.d/terra.repo ]; then
        log "Terra repo already enabled"
        return 0
    fi
    if ! add_repo_file "https://raw.githubusercontent.com/terrapkg/subatomic-repos/main/terra.repo" terra.repo; then
        warn "Could not add Terra repository"
        return 1
    fi
    # Import the signing key now so later (and --assumeno) transactions can read the repo
    $SUDO rpm --import "https://repos.fyralabs.com/terra$(fedora_release)/key.asc" 2>/dev/null || warn "Could not import Terra GPG key"
}

# ----------------------------------------------------------------------------
# Downloads
# ----------------------------------------------------------------------------

# github_asset_url OWNER/REPO REGEX  -> first matching asset of the latest release
github_asset_url() {
    local auth=()
    [ -n "${GITHUB_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
    curl -fsSL "${auth[@]}" -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/$1/releases/latest" |
        grep -oE '"browser_download_url": *"[^"]+"' |
        sed -E 's/.*"(https[^"]+)"$/\1/' |
        grep -E "$2" | head -n1 || true
}

# install_github_binary OWNER/REPO ASSET_REGEX BINARY...
# Downloads a .tar.gz/.tar.xz/.zip release asset and installs the named
# binaries (found anywhere in the archive) into /usr/local/bin.
install_github_binary() {
    local repo="$1" regex="$2"
    shift 2
    local bin missing=0
    for bin in "$@"; do
        command -v "$bin" &>/dev/null || missing=1
    done
    if [ "$missing" -eq 0 ]; then
        log "$* already installed"
        return 0
    fi

    local url
    url="$(github_asset_url "$repo" "$regex")"
    [ -n "$url" ] || die "No release asset matching '$regex' in $repo"
    if is_simulate; then
        url_check "$url"
        log "[simulate] would install $* from $url"
        return 0
    fi

    local tmp file
    tmp="$(mktemp -d)"
    log "Downloading $url"
    curl -fSL --retry 3 -o "$tmp/asset" "$url"
    case "$url" in
    *.zip)
        command -v unzip &>/dev/null || $SUDO dnf install -y unzip
        unzip -q "$tmp/asset" -d "$tmp/x"
        ;;
    *) mkdir -p "$tmp/x" && tar -xf "$tmp/asset" -C "$tmp/x" ;;
    esac
    for bin in "$@"; do
        file="$(find "$tmp/x" -type f -name "$bin" | head -n1)"
        [ -n "$file" ] || die "Binary $bin not found in $url"
        $SUDO install -m 0755 "$file" "/usr/local/bin/$bin"
        log "Installed /usr/local/bin/$bin"
    done
    rm -rf "$tmp"
}

# install_pkg_or_github PKG OWNER/REPO ASSET_REGEX BINARY...
# Tries the rpm (e.g. from COPR) in its own transaction; if that fails or the
# binary is still missing, installs the upstream GitHub release binary instead.
install_pkg_or_github() {
    local pkg="$1" repo="$2" regex="$3"
    shift 3
    if command -v "$1" &>/dev/null; then
        log "$1 already installed"
        return 0
    fi
    if dnf_install "$pkg" && { is_simulate || command -v "$1" &>/dev/null; }; then
        return 0
    fi
    warn "$pkg rpm unavailable or failed to download, using GitHub release from $repo"
    install_github_binary "$repo" "$regex" "$@"
}

# ----------------------------------------------------------------------------
# Python CLI Tools (uv tool)
# ----------------------------------------------------------------------------

ensure_uv() {
    if command -v uv &>/dev/null; then
        return 0
    fi
    if is_simulate; then
        log "[simulate] would ensure uv is installed"
        return 0
    fi
    if dnf_install uv &>/dev/null && command -v uv &>/dev/null; then
        return 0
    fi
    log "Installing uv via official installer..."
    local tmp_sh
    tmp_sh="$(mktemp -t uv_install.XXXXXX.sh)"
    curl -LsSf https://astral.sh/uv/install.sh -o "$tmp_sh"
    log "Downloaded uv installer (sha256: $(sha256sum "$tmp_sh" | awk '{print $1}'))"
    sh "$tmp_sh"
    rm -f "$tmp_sh"
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
}

# uv_tool_install [--python VER] [--with WITH_PKG...] PACKAGE...  (per-user, into ~/.local/bin)
uv_tool_install() {
    ensure_uv
    local with_args=()
    local python_args=()
    local pkgs=()
    while [ $# -gt 0 ]; do
        case "$1" in
        --python)
            shift
            [ $# -gt 0 ] || die "--python requires a version"
            python_args=(--python "$1")
            ;;
        --with)
            shift
            [ $# -gt 0 ] || die "--with requires a package name"
            with_args+=(--with "$1")
            ;;
        *)
            pkgs+=("$1")
            ;;
        esac
        shift
    done

    local pkg
    for pkg in "${pkgs[@]}"; do
        local bin_name="${pkg%%[*}"
        if [ -x "${UV_TOOL_BIN_DIR:-$HOME/.local/bin}/$bin_name" ] && "${UV_TOOL_BIN_DIR:-$HOME/.local/bin}/$bin_name" --version &>/dev/null; then
            log "uv tool $pkg already installed"
        elif is_simulate; then
            curl -fsS -o /dev/null "https://pypi.org/pypi/${bin_name}/json" || die "$pkg not found on PyPI"
            log "[simulate] uv tool $pkg ${python_args[*]:-} ${with_args[*]:-} is available on PyPI"
        else
            if [ ${#python_args[@]} -gt 0 ]; then
                log "Ensuring managed Python ${python_args[1]} via uv..."
                uv python install "${python_args[1]}" 2>/dev/null || true
            fi
            log "Installing $pkg ${python_args[*]:-} ${with_args[*]:-} with uv tool..."
            uv tool install --force "${python_args[@]}" "${with_args[@]}" "$pkg"
        fi
    done
    add_path_line 'export PATH="$HOME/.local/bin:$PATH"'
}

# Backward compatibility alias
pipx_install() {
    uv_tool_install "$@"
}

# ----------------------------------------------------------------------------
# Flatpak
# ----------------------------------------------------------------------------

ensure_flathub() {
    command -v flatpak &>/dev/null || $SUDO dnf install -y flatpak
    $SUDO flatpak remote-add --if-not-exists --system flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true
}

# flatpak_install APP_ID...
flatpak_install() {
    ensure_flathub
    local app
    for app in "$@"; do
        if flatpak info --system "$app" &>/dev/null || flatpak info --user "$app" &>/dev/null || flatpak info "$app" &>/dev/null 2>&1; then
            log "Flatpak $app already installed"
        elif is_simulate || in_container; then
            # Flatpak apps need a real session/bwrap; just confirm they exist on Flathub
            if flatpak remote-info --system flathub "$app" &>/dev/null || flatpak remote-info --user flathub "$app" &>/dev/null; then
                log "[container/simulate] Flatpak $app verified on Flathub"
            else
                warn "Could not verify Flatpak $app on Flathub (container mode or network issue), skipping install"
            fi
        else
            log "Installing flatpak $app"
            $SUDO flatpak install -y --noninteractive --system flathub "$app"
        fi
    done
}

# ----------------------------------------------------------------------------
# System integration
# ----------------------------------------------------------------------------

# enable_service UNIT [--now]
enable_service() {
    if in_container; then
        warn "Container detected, not enabling $1"
        return 0
    fi
    if is_simulate; then
        log "[simulate] would enable service $1"
        return 0
    fi
    if ! command -v systemctl &>/dev/null; then
        warn "systemctl not found, skipping service $1"
        return 0
    fi
    if systemctl list-unit-files "$1" &>/dev/null; then
        $SUDO systemctl enable ${2:-} "$1" || warn "Could not enable $1"
    else
        warn "Unit $1 not found"
    fi
}

# enable_user_service UNIT
enable_user_service() {
    if in_container; then
        warn "Container detected, not enabling user unit $1"
        return 0
    fi
    if is_simulate; then
        log "[simulate] would enable user unit $1"
        return 0
    fi
    if ! command -v systemctl &>/dev/null; then
        warn "systemctl not found, skipping user unit $1"
        return 0
    fi
    systemctl --user enable --now "$1" 2>/dev/null || warn "Could not enable user unit $1"
}

# add_path_line LINE  (appends to ~/.zshrc and ~/.bashrc once)
add_path_line() {
    if is_simulate; then
        log "[simulate] would add to ~/.zshrc and ~/.bashrc: $1"
        return 0
    fi
    local rc
    for rc in "$HOME/.zshrc" "$HOME/.bashrc"; do
        touch "$rc"
        grep -qxF "$1" "$rc" || printf '\n%s\n' "$1" >>"$rc"
    done
}

# grub_add_args ARG...  (Fedora uses grubby / BLS entries)
grub_add_args() {
    if in_container; then
        warn "Container detected, not changing kernel arguments ($*)"
        return 0
    fi
    if is_simulate; then
        log "[simulate] would add kernel arguments: $*"
        return 0
    fi
    command -v grubby &>/dev/null || $SUDO dnf install -y grubby
    $SUDO grubby --update-kernel=ALL --args="$*"
    log "Kernel arguments added: $*"
}
