#!/usr/bin/env bash
set -euo pipefail

# VirtualBox Host Setup for Arch Linux
# Follows the ArchWiki VirtualBox guide:
#   - Core packages: virtualbox, virtualbox-host-dkms, virtualbox-guest-iso
#     (virtualbox-host-modules-arch/-lts were replaced by virtualbox-host-dkms)
#   - Matching kernel headers for installed Arch kernels (DKMS build requirement)
#   - vboxusers group membership (USB passthrough & vboxweb.service)
#   - /etc/vbox/networks.conf for Host-Only networking subnets
#   - KVM coexistence on Linux 6.12+ (options kvm enable_virt_at_load=0)
#   - Wayland XCB compatibility (QT_QPA_PLATFORM=xcb)
#   - Oracle Extension Pack via AUR by default (virtualbox-ext-oracle, PUEL license;
#     pass --no-extpack to skip)

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1"
}

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --no-extpack       Skip installing virtualbox-ext-oracle from AUR (installed by
                     default; PUEL license: free for personal/evaluation use; adds
                     USB 2.0/3.0, VRDP, disk encryption, and NVMe boot).
  --no-kvm-coexist   Do not write /etc/modprobe.d/kvm.conf (enable_virt_at_load=0).
  --no-wayland-fix   Do not create XCB Wayland launcher/wrapper overrides.
  -h, --help         Show this help message and exit.
EOF
}

INSTALL_EXTPACK=true
CONFIGURE_KVM_COEXIST=true
CONFIGURE_WAYLAND_FIX=true

while [ $# -gt 0 ]; do
    case "$1" in
    --no-extpack) INSTALL_EXTPACK=false ;;
    --no-kvm-coexist) CONFIGURE_KVM_COEXIST=false ;;
    --no-wayland-fix) CONFIGURE_WAYLAND_FIX=false ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        echo "Error: unknown option: $1" >&2
        usage >&2
        exit 1
        ;;
    esac
    shift
done

SUDO="sudo"
if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
fi

TARGET_USER="${SYS_USER:-${SUDO_USER:-${USER:-$(id -un)}}}"
if [ "$TARGET_USER" = "root" ]; then
    TARGET_USER="$(logname 2>/dev/null || echo "")"
fi
USER_HOME=""
if [ -n "$TARGET_USER" ] && [ "$TARGET_USER" != "root" ]; then
    USER_HOME="$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)"
fi

kernel_has_kvm_virt_at_load() {
    if [ -e /sys/module/kvm/parameters/enable_virt_at_load ]; then
        return 0
    fi
    local kver major minor
    kver="$(uname -r 2>/dev/null || echo "")"
    major="${kver%%.*}"
    minor="${kver#*.}"
    minor="${minor%%[^0-9]*}"
    if [[ "$major" =~ ^[0-9]+$ ]] && [[ "$minor" =~ ^[0-9]+$ ]]; then
        if [ "$major" -gt 6 ] || { [ "$major" -eq 6 ] && [ "$minor" -ge 12 ]; }; then
            return 0
        fi
    fi
    return 1
}

log "Starting VirtualBox host setup on Arch Linux..."

# 1. Detect installed Arch kernels and install matching headers + VirtualBox packages
running_kernel="$(uname -r 2>/dev/null || echo "unknown")"
kernel_pkgs=(linux linux-lts linux-zen linux-hardened)
header_pkgs=()

for kpkg in "${kernel_pkgs[@]}"; do
    if pacman -Q "$kpkg" &>/dev/null && ! pacman -Q "${kpkg}-headers" &>/dev/null; then
        header_pkgs+=("${kpkg}-headers")
    fi
done

if [ ${#header_pkgs[@]} -eq 0 ] && [ ! -d "/usr/lib/modules/${running_kernel}/build" ]; then
    case "$running_kernel" in
    *-lts*) header_pkgs+=("linux-lts-headers") ;;
    *-zen*) header_pkgs+=("linux-zen-headers") ;;
    *-hardened*) header_pkgs+=("linux-hardened-headers") ;;
    *)
        log "WARN: No standard Arch kernel package detected for '$running_kernel'."
        log "WARN: Install matching kernel headers manually so DKMS can compile vboxdrv."
        ;;
    esac
fi

vbox_packages=(
    "${header_pkgs[@]}"
    virtualbox
    virtualbox-host-dkms
    virtualbox-guest-iso
)
if ! pacman -Q dkms &>/dev/null; then
    vbox_packages=(dkms "${vbox_packages[@]}")
fi

log "Installing VirtualBox packages via pacman: ${vbox_packages[*]}"
$SUDO pacman -S --needed --noconfirm "${vbox_packages[@]}"

# 2. Add target user to vboxusers group (USB passthrough & vboxweb.service)
if [ -n "$TARGET_USER" ] && [ "$TARGET_USER" != "root" ]; then
    if getent group vboxusers &>/dev/null; then
        log "Adding $TARGET_USER to vboxusers group..."
        $SUDO usermod -aG vboxusers "$TARGET_USER"
    else
        log "WARN: vboxusers group not found; skipping group assignment."
    fi
fi

# 3. Allow common RFC1918 subnets for Host-Only networking (ArchWiki / VirtualBox manual)
# Default restricts Host-Only adapters to 192.168.56.0/21; never overwrite existing config.
if [ ! -f /etc/vbox/networks.conf ]; then
    log "Creating /etc/vbox/networks.conf for Host-Only networking subnets..."
    $SUDO mkdir -p /etc/vbox
    $SUDO tee /etc/vbox/networks.conf >/dev/null <<'EOF'
# Allowed IP ranges for VirtualBox Host-Only networks (default: 192.168.56.0/21)
* 10.0.0.0/8 192.168.0.0/16
EOF
else
    log "/etc/vbox/networks.conf already exists; leaving unchanged."
fi

# 4. KVM coexistence on Linux 6.12+
# Since kernel 6.12, KVM locks VMX/SVM on module load (enable_virt_at_load=1), causing
# VERR_VMX_IN_VMX_ROOT_MODE / VERR_SVM_IN_USE in VirtualBox. Setting it to 0 lets KVM
# acquire hardware virtualization on demand only when a KVM/QEMU guest runs.
kvm_reboot_needed=false
if [ "$CONFIGURE_KVM_COEXIST" = true ] && kernel_has_kvm_virt_at_load; then
    if grep -qsE '(^|[[:space:]])kvm\.enable_virt_at_load=' /proc/cmdline 2>/dev/null; then
        log "kvm.enable_virt_at_load is already set on the kernel command line."
    elif grep -rqsE '^[[:space:]]*options[[:space:]]+kvm[[:space:]].*enable_virt_at_load=' /etc/modprobe.d 2>/dev/null; then
        log "KVM enable_virt_at_load option is already configured under /etc/modprobe.d/."
    else
        log "Configuring /etc/modprobe.d/kvm.conf (options kvm enable_virt_at_load=0) for Linux 6.12+ compatibility..."
        $SUDO mkdir -p /etc/modprobe.d
        if [ -f /etc/modprobe.d/kvm.conf ]; then
            printf '\n# Allow VirtualBox to coexist with KVM on Linux 6.12+\noptions kvm enable_virt_at_load=0\n' | $SUDO tee -a /etc/modprobe.d/kvm.conf >/dev/null
        else
            $SUDO tee /etc/modprobe.d/kvm.conf >/dev/null <<'EOF'
# Allow VirtualBox to coexist with KVM on Linux 6.12+ (avoids VERR_VMX_IN_VMX_ROOT_MODE / VERR_SVM_IN_USE).
# KVM still enables hardware virtualization on demand when a KVM/QEMU guest starts.
options kvm enable_virt_at_load=0
EOF
        fi
    fi

    if [ -r /sys/module/kvm/parameters/enable_virt_at_load ]; then
        cur_kvm_virt="$(cat /sys/module/kvm/parameters/enable_virt_at_load 2>/dev/null || echo "")"
        if [ "$cur_kvm_virt" = "Y" ] || [ "$cur_kvm_virt" = "1" ]; then
            kvm_reboot_needed=true
        fi
    fi
fi

# 5. Load VirtualBox host kernel modules immediately
# virtualbox-host-dkms also installs /usr/lib/modules-load.d/virtualbox-host-dkms.conf for boot.
modules_ok=false
if [ ! -d "/usr/lib/modules/${running_kernel}/build" ]; then
    log "WARN: Headers for running kernel '${running_kernel}' not found at /usr/lib/modules/${running_kernel}/build."
    log "WARN: If you recently upgraded the kernel, reboot into the new kernel (or install matching headers)."
else
    log "Loading VirtualBox host kernel modules (vboxdrv, vboxnetadp, vboxnetflt)..."
    if lsmod | grep -q '^vboxdrv ' && command -v vboxreload &>/dev/null; then
        $SUDO vboxreload 2>/dev/null || log "WARN: vboxreload failed; close running VMs and re-run 'sudo vboxreload' or reboot."
    else
        $SUDO modprobe -a vboxdrv vboxnetadp vboxnetflt 2>/dev/null || true
    fi

    if lsmod | grep -q '^vboxdrv '; then
        modules_ok=true
    else
        log "WARN: vboxdrv did not load. Check 'dkms status', reboot if the kernel was upgraded,"
        log "WARN: and if UEFI Secure Boot is enabled, sign the vbox*.ko modules or disable Secure Boot."
    fi
fi

# 6. Oracle VirtualBox Extension Pack (AUR: virtualbox-ext-oracle, PUEL license)
if [ "$INSTALL_EXTPACK" = true ]; then
    log "NOTE: virtualbox-ext-oracle uses the Oracle PUEL license (free for personal/evaluation use only)."
    if [ "$(id -u)" -eq 0 ]; then
        log "WARN: Cannot run AUR helper as root. Run 'paru -S virtualbox-ext-oracle' as ${TARGET_USER:-a normal user}."
    else
        aur_helper=""
        if command -v paru &>/dev/null; then
            aur_helper="paru"
        elif command -v yay &>/dev/null; then
            aur_helper="yay"
        else
            log "Neither paru nor yay found. Installing paru-bin via arch/apps/paru.sh..."
            apps_dir="$(dirname "${BASH_SOURCE[0]}")/../apps"
            if [ -f "$apps_dir/paru.sh" ] && bash "$apps_dir/paru.sh" && command -v paru &>/dev/null; then
                aur_helper="paru"
            elif [ -f "$apps_dir/yay.sh" ] && bash "$apps_dir/yay.sh" && command -v yay &>/dev/null; then
                aur_helper="yay"
            fi
        fi

        if [ -n "$aur_helper" ]; then
            log "Installing virtualbox-ext-oracle via $aur_helper..."
            if ! "$aur_helper" -S --needed --noconfirm virtualbox-ext-oracle; then
                vbox_ver="$(VBoxManage --version 2>/dev/null | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || echo "<version>")"
                log "WARN: AUR install of virtualbox-ext-oracle failed (AUR may lag behind extra/virtualbox)."
                log "WARN: Manual install:"
                log "  curl -LO https://download.virtualbox.org/virtualbox/${vbox_ver}/Oracle_VirtualBox_Extension_Pack-${vbox_ver}.vbox-extpack"
                log "  sudo VBoxManage extpack install --replace Oracle_VirtualBox_Extension_Pack-${vbox_ver}.vbox-extpack"
            fi
        else
            log "WARN: No AUR helper available; skipping virtualbox-ext-oracle."
        fi
    fi
fi

# 7. Wayland compatibility (force XCB via XWayland per ArchWiki)
if [ "$CONFIGURE_WAYLAND_FIX" = true ] && [ -n "$USER_HOME" ] && [ -d "$USER_HOME" ]; then
    log "Configuring Wayland compatibility (QT_QPA_PLATFORM=xcb) for ${TARGET_USER}..."
    local_bin="$USER_HOME/.local/bin"
    local_apps="$USER_HOME/.local/share/applications"
    mkdir -p "$local_bin" "$local_apps"

    if [ -x /usr/bin/virtualbox ]; then
        cat <<'EOF' >"$local_bin/virtualbox"
#!/usr/bin/env bash
export QT_QPA_PLATFORM=xcb
exec /usr/bin/virtualbox "$@"
EOF
        chmod +x "$local_bin/virtualbox"
    fi

    if [ -f /usr/share/applications/virtualbox.desktop ]; then
        sed -E '/^Exec=/ { /QT_QPA_PLATFORM=/! s~^Exec=(/usr/bin/)?(VirtualBox|virtualbox)([[:space:]]|$)~Exec=env QT_QPA_PLATFORM=xcb \1\2\3~ }' \
            /usr/share/applications/virtualbox.desktop >"$local_apps/virtualbox.desktop"
    fi

    if [ "$(id -u)" -eq 0 ] && [ -n "$TARGET_USER" ]; then
        target_group="$(id -gn "$TARGET_USER" 2>/dev/null || echo "$TARGET_USER")"
        chown "$TARGET_USER:$target_group" "$local_bin" "$local_apps"
        [ -f "$local_bin/virtualbox" ] && chown "$TARGET_USER:$target_group" "$local_bin/virtualbox"
        [ -f "$local_apps/virtualbox.desktop" ] && chown "$TARGET_USER:$target_group" "$local_apps/virtualbox.desktop"
    fi

    if [ "$(id -u)" -ne 0 ] && command -v update-desktop-database &>/dev/null; then
        update-desktop-database "$local_apps" 2>/dev/null || true
    fi
fi

echo ""
echo "=========================================="
echo "VirtualBox host setup complete!"
echo "  Modules loaded:    ${modules_ok}"
echo "  Guest ISO:         /usr/lib/virtualbox/additions/VBoxGuestAdditions.iso"
echo "                     (For Arch Linux guests, install virtualbox-guest-utils inside the guest)"
echo "  Verify:            lsmod | grep vbox && dkms status"
if [ -n "$TARGET_USER" ] && [ "$TARGET_USER" != "root" ]; then
    echo "  Group change:      Log out and back in for 'vboxusers' membership to apply."
fi
if [ "$INSTALL_EXTPACK" = false ]; then
    echo "  Extension Pack:    Skipped (--no-extpack). Install virtualbox-ext-oracle (AUR, PUEL)"
    echo "                     or virtualbox-ext-vnc (extra, open-source VNC) if needed."
fi
if [ "$kvm_reboot_needed" = true ]; then
    kvm_vendor_mod="kvm_intel"
    if [ -d /sys/module/kvm_amd ] || grep -q AuthenticAMD /proc/cpuinfo 2>/dev/null; then
        kvm_vendor_mod="kvm_amd"
    fi
    echo "  KVM coexistence:   Reboot to apply enable_virt_at_load=0, or run temporarily (no KVM VMs active):"
    echo "                     sudo modprobe -r ${kvm_vendor_mod} kvm"
fi
if [ "$modules_ok" = false ]; then
    echo "  Kernel modules:    Check 'dkms status', reboot if kernel was updated, or sign modules for Secure Boot."
fi
if [[ "${XDG_CURRENT_DESKTOP:-}" == *GNOME* ]]; then
    echo "  GNOME Wayland:     Allow shortcut grab in guests with:"
    echo "                     gsettings set org.gnome.mutter.wayland xwayland-grab-access-rules \"['VirtualBox Machine']\""
fi
echo "  Future updates:    Run 'sudo vboxreload' after VirtualBox/kernel updates to reload without rebooting."
echo "=========================================="
