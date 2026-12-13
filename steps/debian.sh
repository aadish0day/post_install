#!/usr/bin/env bash
# Debian / Ubuntu step implementations and plan builder

step_debian_productivity() {
    local apps_str="$1"
    if [ "${DRY_RUN_MODE:-false}" = true ]; then return 0; fi
    PROD_APPS="$apps_str" run_module "debian/apps/productivity.sh"
}

debian_needs_pacstall() {
    case "${CFG_DESKTOP:-none}" in
    kde | i3 | bspwm | tiling | both) return 0 ;;
    esac

    [ "${CFG_GAMING:-false}" = true ] && return 0

    if [ "${CFG_CODING:-false}" = true ]; then
        local tool
        for tool in ${CFG_CODING_TOOLS[@]+"${CFG_CODING_TOOLS[@]}"}; do
            case "$tool" in
            vscode | android_studio) return 0 ;;
            esac
        done
    fi

    if [ "${CFG_PRODUCTIVITY:-false}" = true ]; then
        local app
        for app in ${CFG_PROD_APPS[@]+"${CFG_PROD_APPS[@]}"}; do
            case "$app" in
            ani_cli | anydesk | thorium | zen | vesktop | obsidian) return 0 ;;
            esac
        done
    fi

    return 1
}

debian_needs_flatpak() {
    [ "${CFG_DESKTOP:-none}" = "kde" ] && return 0

    if [ "${CFG_CODING:-false}" = true ]; then
        local tool
        for tool in ${CFG_CODING_TOOLS[@]+"${CFG_CODING_TOOLS[@]}"}; do
            [ "$tool" = "android_studio" ] && return 0
        done
    fi

    if [ "${CFG_PRODUCTIVITY:-false}" = true ]; then
        local app
        for app in ${CFG_PROD_APPS[@]+"${CFG_PROD_APPS[@]}"}; do
            case "$app" in
            zen | obsidian | localsend) return 0 ;;
            esac
        done
    fi

    return 1
}

build_plan_debian() {
    local distro_dir="${SCRIPT_DIR}/debian"

    plan_managed_app "docker"
    plan_managed_app "lazydocker"
    plan_managed_app "neovim"
    plan_managed_app "coding"
    plan_managed_app "gaming"
    plan_managed_app "aiml"
    plan_managed_app "productivity"
    plan_managed_app "markitdown"
    plan_managed_app "xdm"
    plan_managed_app "uscreen"
    plan_managed_app "advcpmv"
    plan_managed_app "craft"
    plan_managed_app "burp"

    if [ "${CFG_DEBIAN_SUDO:-true}" = true ] && [ -f "$distro_dir/system/sudo.sh" ]; then
        plan_add "Configure Sudo & User Privileges (debian/system/sudo.sh)" run_module "debian/system/sudo.sh" "${SYS_USER:-$USER}"
    fi

    if [ -f "$distro_dir/system/repos.sh" ]; then
        plan_add "Configure System Repositories (debian/system/repos.sh)" run_module "debian/system/repos.sh"
    fi

    if debian_needs_pacstall && [ -f "$distro_dir/system/pacstall.sh" ]; then
        plan_add "Install Pacstall AUR Helper for Debian (debian/system/pacstall.sh)" run_module "debian/system/pacstall.sh"
    fi

    if debian_needs_flatpak && [ -f "$distro_dir/system/flatpak.sh" ]; then
        plan_add "Configure Flatpak & Flathub (debian/system/flatpak.sh)" run_module "debian/system/flatpak.sh"
    fi

    if [ -f "$distro_dir/system/base.sh" ]; then
        plan_add "Install Base Packages (debian/system/base.sh)" run_module "debian/system/base.sh"
    fi

    if [ "${CFG_AMD_GPU:-false}" = true ] && [ -f "$distro_dir/hardware/gpu/amd.sh" ]; then
        plan_add "Configure AMD Graphics Drivers (debian/hardware/gpu/amd.sh)" run_module "debian/hardware/gpu/amd.sh"
    fi

    if [ "${CFG_INTEL_GPU:-false}" = true ] && [ -f "$distro_dir/hardware/gpu/intel.sh" ]; then
        plan_add "Configure Intel Graphics Drivers (debian/hardware/gpu/intel.sh)" run_module "debian/hardware/gpu/intel.sh"
    fi

    if [ "${CFG_NVIDIA_GPU:-false}" = true ] && [ -f "$distro_dir/hardware/gpu/nvidia.sh" ]; then
        plan_add "Configure NVIDIA Graphics Drivers (debian/hardware/gpu/nvidia.sh)" run_module "debian/hardware/gpu/nvidia.sh"
    fi

    if [ "${CFG_ASUS:-false}" = true ] && [ -f "$distro_dir/hardware/asus.sh" ]; then
        plan_add "Configure ASUS ROG Tools (debian/hardware/asus.sh)" run_module "debian/hardware/asus.sh" "${CFG_ASUS_LIMIT:-85}"
    fi

    if [ "${CFG_DESKTOP:-none}" = "kde" ] && [ -f "$distro_dir/desktop/kde.sh" ]; then
        plan_add "Install KDE Plasma Desktop (debian/desktop/kde.sh)" run_module "debian/desktop/kde.sh"
    elif [ "${CFG_DESKTOP:-none}" = "i3" ] && [ -f "$distro_dir/desktop/tiling.sh" ]; then
        plan_add "Install i3 Tiling Window Manager (debian/desktop/tiling.sh i3)" run_module "debian/desktop/tiling.sh" "i3"
    elif [ "${CFG_DESKTOP:-none}" = "bspwm" ] && [ -f "$distro_dir/desktop/tiling.sh" ]; then
        plan_add "Install BSPWM Tiling Window Manager (debian/desktop/tiling.sh bspwm)" run_module "debian/desktop/tiling.sh" "bspwm"
    elif [ "${CFG_DESKTOP:-none}" = "tiling" ] || [ "${CFG_DESKTOP:-none}" = "both" ]; then
        if [ -f "$distro_dir/desktop/tiling.sh" ]; then
            plan_add "Install X11 Tiling Window Managers (debian/desktop/tiling.sh both)" run_module "debian/desktop/tiling.sh" "both"
        fi
    fi

    # tiling.sh configures the touchpad itself; run it separately for every other desktop
    case "${CFG_DESKTOP:-none}" in
    i3 | bspwm | tiling | both) ;;
    *)
        if [ "${CFG_TOUCHPAD:-false}" = true ] && [ -f "$distro_dir/hardware/touchpad.sh" ]; then
            plan_add "Configure Touchpad (debian/hardware/touchpad.sh)" run_module "debian/hardware/touchpad.sh"
        fi
        ;;
    esac

    if [ "${CFG_DESKTOP:-none}" != "none" ] && [ -f "$distro_dir/desktop/theme.sh" ]; then
        plan_add "Configure Desktop Theme and Fonts (debian/desktop/theme.sh)" run_module "debian/desktop/theme.sh"
    fi

    if [ "${CFG_KVM:-false}" = true ] && [ -f "$distro_dir/virt/kvm-qemu.sh" ]; then
        plan_add "Setup KVM, QEMU & virt-manager (debian/virt/kvm-qemu.sh)" run_module "debian/virt/kvm-qemu.sh"
    fi

    if [ "${CFG_VMWARE:-false}" = true ] && [ -f "$distro_dir/virt/vmware-workstation.sh" ]; then
        plan_add "Install VMware Workstation (debian/virt/vmware-workstation.sh)" run_module "debian/virt/vmware-workstation.sh"
    fi

    if [ "${CFG_DOCKER:-false}" = true ] && [ -f "$distro_dir/apps/docker.sh" ]; then
        plan_add "Install Docker Engine (debian/apps/docker.sh)" run_module "debian/apps/docker.sh"

        if [ -f "$distro_dir/apps/lazydocker.sh" ]; then
            plan_add "Install lazydocker TUI (debian/apps/lazydocker.sh)" run_module "debian/apps/lazydocker.sh"
        fi
    fi

    if [ "${CFG_CODING:-false}" = true ] && [ -n "${CFG_CODING_TOOLS+x}" ] && [ "${#CFG_CODING_TOOLS[@]}" -gt 0 ] && [ -f "$distro_dir/apps/coding.sh" ]; then
        plan_add "Install Developer Suite (debian/apps/coding.sh)" run_module "debian/apps/coding.sh" "${CFG_CODING_TOOLS[@]}"
    fi

    local -a burp_args=(--skip-launch)
    if [ "${CFG_SECURITY_BURP:-false}" = true ] && [ -f "$distro_dir/apps/burp/install.sh" ]; then
        plan_add "Setup Burp Suite Professional (debian/apps/burp/install.sh)" run_module "debian/apps/burp/install.sh" "${burp_args[@]}"
    fi

    if [ "${CFG_GAMING:-false}" = true ] && [ -f "$distro_dir/apps/gaming.sh" ]; then
        plan_add "Setup Gaming Stack (debian/apps/gaming.sh)" run_module "debian/apps/gaming.sh"
    fi

    if [ "${CFG_AIML:-false}" = true ] && [ -f "$distro_dir/apps/aiml.sh" ]; then
        plan_add "Install ROCm & AI/ML Acceleration Suite (debian/apps/aiml.sh)" run_module "debian/apps/aiml.sh"
    fi

    if [ "${CFG_PRODUCTIVITY:-false}" = true ] && [ -f "$distro_dir/apps/productivity.sh" ] && [ -n "${CFG_PROD_APPS+x}" ] && [ "${#CFG_PROD_APPS[@]}" -gt 0 ]; then
        plan_add "Install Productivity Applications (debian/apps/productivity.sh - ${#CFG_PROD_APPS[@]} apps)" \
            step_debian_productivity "${CFG_PROD_APPS[*]}"

        local has_xdm=false has_uscreen=false p
        for p in ${CFG_PROD_APPS[@]+"${CFG_PROD_APPS[@]}"}; do
            if [ "$p" = "xdm" ]; then
                has_xdm=true
            elif [ "$p" = "uscreen" ]; then
                has_uscreen=true
            fi
        done
        if [ "$has_xdm" = true ] && [ -f "$distro_dir/apps/xdm.sh" ]; then
            plan_add "Install XDM Download Manager (debian/apps/xdm.sh)" run_module "debian/apps/xdm.sh"
        fi
        if [ "$has_uscreen" = true ] && [ -f "$distro_dir/apps/uscreen.sh" ]; then
            plan_add "Install UScreen USB Second Display (debian/apps/uscreen.sh)" run_module "debian/apps/uscreen.sh"
        fi
    fi

    if [ "${CFG_CRAFT:-false}" = true ] && [ -f "$distro_dir/apps/craft.sh" ]; then
        plan_add "Install ArtCraft Suite (wordcraft, gridcraft, deckcraft, photocraft, filmcraft)" run_module "debian/apps/craft.sh"
    fi

    append_extra_scripts "$distro_dir" "debian"

    if [ -f "$distro_dir/system/shell.sh" ]; then
        plan_add "Configure Shell & Terminal Utilities (debian/system/shell.sh)" run_module "debian/system/shell.sh"
    fi
}
