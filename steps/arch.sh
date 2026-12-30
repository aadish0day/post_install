#!/usr/bin/env bash
# Arch Linux step implementations and plan builder

arch_kernel_headers() {
    local kver
    kver="$(uname -r 2>/dev/null || echo "")"
    case "$kver" in
    *-lts*) echo "linux-lts-headers" ;;
    *-zen*) echo "linux-zen-headers" ;;
    *-hardened*) echo "linux-hardened-headers" ;;
    *) echo "linux-headers" ;;
    esac
}

# shellcheck source=lib/arch-multilib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/arch-multilib.sh"

step_arch_aur_helper() {
    local choice="${1:-paru}"
    if [ "${DRY_RUN_MODE:-false}" = true ]; then return 0; fi

    local primary="$choice"
    local secondary="yay"
    if [ "$primary" = "yay" ]; then
        secondary="paru"
    fi

    log "Attempting to install primary AUR helper ($primary)..."
    if run_module "arch/apps/${primary}.sh"; then
        log "Successfully installed $primary"
        return 0
    fi

    warn "Failed to install $primary. Attempting fallback AUR helper ($secondary)..."
    if run_module "arch/apps/${secondary}.sh"; then
        log "Successfully installed fallback AUR helper $secondary"
        return 0
    fi

    err "Failed to install both $primary and $secondary AUR helpers."
    return 1
}

step_arch_mirrors() {
    if [ "${DRY_RUN_MODE:-false}" = true ]; then return 0; fi

    if [ -f /etc/pacman.d/mirrorlist ]; then
        log "Backing up current mirrorlist to /etc/pacman.d/mirrorlist.bak..."
        # Keep the first (original) backup; do not overwrite it with an already-ranked list
        [ -f /etc/pacman.d/mirrorlist.bak ] || sudo cp -f /etc/pacman.d/mirrorlist /etc/pacman.d/mirrorlist.bak 2>/dev/null || true
    fi
    local countries="${CFG_MIRROR_COUNTRIES-India,Singapore}"
    local country_codes="${CFG_MIRROR_CC-IN SG}"

    if ! command -v reflector &>/dev/null; then
        log "Reflector not found, attempting installation..."
        sudo pacman -S --needed reflector --noconfirm 2>/dev/null || {
            warn "Could not install reflector via pacman; falling back to direct mirrorlist retrieval."
        }
    fi

    local ranked=false
    if command -v reflector &>/dev/null; then
        if [ -n "$countries" ]; then
        log "Ranking fastest regional HTTPS mirrors ($countries) via reflector..."
        if timeout 60s sudo reflector --latest 20 --fastest 5 --protocol https \
            --connection-timeout 5 --download-timeout 5 --threads 8 \
            --country "$countries" --sort rate --save /etc/pacman.d/mirrorlist 2>/dev/null; then
            if [ -s /etc/pacman.d/mirrorlist ] && grep -q "^Server" /etc/pacman.d/mirrorlist; then
                log "Successfully ranked regional mirrors."
                ranked=true
            fi
        fi
        fi

        if [ "$ranked" = false ]; then
            warn "Regional reflector search timed out or returned no mirrors; falling back to global fastest mirrors..."
            if timeout 60s sudo reflector --latest 20 --fastest 5 --protocol https \
                --connection-timeout 5 --download-timeout 5 --threads 8 \
                --sort rate --save /etc/pacman.d/mirrorlist 2>/dev/null; then
                if [ -s /etc/pacman.d/mirrorlist ] && grep -q "^Server" /etc/pacman.d/mirrorlist; then
                    log "Successfully ranked global mirrors."
                    ranked=true
                fi
            fi
        fi
    fi

    if [ "$ranked" = false ]; then
        warn "Reflector unavailable or failed; fetching verified active mirrors from archlinux.org..."
        local tmp_mirrorlist
        tmp_mirrorlist="$(mktemp 2>/dev/null || echo "/tmp/mirrorlist.$$")"
        local cc_query="" cc
        for cc in $country_codes; do cc_query+="country=${cc}&"; done
        if [ -n "$cc_query" ] && curl -fsSL "https://archlinux.org/mirrorlist/?${cc_query}protocol=https&ip_version=4&use_mirror_status=on" >"$tmp_mirrorlist" 2>/dev/null && grep -q "^#Server" "$tmp_mirrorlist"; then
            sed -i 's/^#Server/Server/' "$tmp_mirrorlist"
            sudo cp -f "$tmp_mirrorlist" /etc/pacman.d/mirrorlist
            ranked=true
        elif curl -fsSL "https://archlinux.org/mirrorlist/?country=all&protocol=https&ip_version=4&use_mirror_status=on" >"$tmp_mirrorlist" 2>/dev/null && grep -q "^#Server" "$tmp_mirrorlist"; then
            sed -i 's/^#Server/Server/' "$tmp_mirrorlist"
            head -n 30 "$tmp_mirrorlist" | sudo tee /etc/pacman.d/mirrorlist >/dev/null
            ranked=true
        fi
        rm -f "$tmp_mirrorlist" 2>/dev/null || true
    fi

    if [ "$ranked" = false ]; then
        warn "Mirrorlist update failed; restoring previous mirrorlist."
        if [ -f /etc/pacman.d/mirrorlist.bak ]; then
            sudo cp -f /etc/pacman.d/mirrorlist.bak /etc/pacman.d/mirrorlist
        fi
    fi

    ensure_multilib || return 1
    log "Synchronizing package databases with updated mirrors..."
    sudo pacman -Syu --noconfirm
}

step_arch_base_pkgs() {
    if [ "${DRY_RUN_MODE:-false}" = true ]; then return 0; fi
    ensure_multilib || return 1
    local base_file="${SCRIPT_DIR:-.}/arch/packages.txt"
    local pkgs=()
    local kheaders
    kheaders="$(arch_kernel_headers)"
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        line="${line// /}"
        [ -z "$line" ] && continue
        if [ "$line" = "linux-headers" ]; then
            pkgs+=("$kheaders")
        else
            pkgs+=("$line")
        fi
    done <"$base_file"

    if [ ${#pkgs[@]} -gt 0 ]; then
        sudo pacman -S --needed --noconfirm "${pkgs[@]}" || return 1
    fi

    if command -v git &>/dev/null && command -v git-lfs &>/dev/null; then
        git lfs install --skip-repo
    fi
}

step_arch_ansifilter() {
    if [ "${DRY_RUN_MODE:-false}" = true ]; then return 0; fi
    if command -v ansifilter &>/dev/null; then return 0; fi
    local aur
    aur="$(aur_cmd)"
    if [ -z "$aur" ]; then
        warn "No AUR helper found; skipping ansifilter (required for clean tmux-logging output)."
        return 0
    fi
    "$aur" -S --needed --noconfirm ansifilter || warn "Failed to install ansifilter from AUR."
}

step_arch_coding() {
    if [ "${DRY_RUN_MODE:-false}" = true ]; then return 0; fi
    local pacman_pkgs=()
    local pkgs=()
    local run_flutter=false
    local -a coding_tools=()
    if [ -n "${CFG_CODING_TOOLS+x}" ]; then
        coding_tools=("${CFG_CODING_TOOLS[@]}")
    fi
    local t
    for t in "${coding_tools[@]}"; do
        case "$t" in
        neovim) pacman_pkgs+=("neovim") ;;
        vscode) pkgs+=("visual-studio-code-bin") ;;
        cursor) pkgs+=("cursor-bin") ;;
        claude_code) pkgs+=("claude-code") ;;
        android_studio) pkgs+=("android-studio") ;;
        flutter)
            pkgs+=("flutter-bin")
            run_flutter=true
            ;;
        antigravity) pkgs+=("antigravity-cli" "antigravity-ide") ;;
        esac
    done

    if [ ${#pacman_pkgs[@]} -gt 0 ]; then
        sudo pacman -S --needed --noconfirm "${pacman_pkgs[@]}" || return 1
    fi

    if [ ${#pkgs[@]} -gt 0 ]; then
        local aur
        aur="$(aur_cmd)"
        if [ -z "$aur" ]; then
            echo "Error: no AUR helper found (paru or yay required for coding tools: ${pkgs[*]})" >&2
            return 1
        fi
        "$aur" -S --needed --noconfirm "${pkgs[@]}" || return 1
    fi

    if [ "$run_flutter" = true ] && [ -f "${SCRIPT_DIR:-.}/arch/apps/flutter.sh" ]; then
        run_module "arch/apps/flutter.sh"
    fi
}

step_arch_aiml() {
    if [ "${DRY_RUN_MODE:-false}" = true ]; then return 0; fi
    if ! lspci 2>/dev/null | grep -qE '\[AMD/ATI\]'; then
        warn "ROCm/AI-ML suite skipped: no AMD GPU detected."
        return 0
    fi
    sudo pacman -S --needed --noconfirm \
        rocm-llvm rocm-opencl-runtime rocm-opencl-sdk rocm-hip-sdk rocm-ml-libraries \
        rocm-openmp hipify-clang rocminfo opencl-headers libclc ocl-icd \
        python-pytorch-rocm python-onnxruntime-rocm
}

step_arch_prod_apps() {
    if [ "${DRY_RUN_MODE:-false}" = true ]; then return 0; fi
    local aur
    aur="$(aur_cmd)"
    if [ -z "$aur" ]; then
        echo "Error: no AUR helper found (paru or yay required for productivity apps)" >&2
        return 1
    fi
    local prod_pkgs=()
    local need_thorium=false
    local -a prod_apps=()
    if [ -n "${CFG_PROD_APPS+x}" ]; then
        prod_apps=("${CFG_PROD_APPS[@]}")
    fi
    local p
    for p in "${prod_apps[@]}"; do
        case "$p" in
        thorium) need_thorium=true ;;
        zen) prod_pkgs+=("zen-browser-bin") ;;
        vesktop) prod_pkgs+=("vesktop-bin") ;;
        localsend) prod_pkgs+=("localsend-bin") ;;
        anydesk) prod_pkgs+=("anydesk-bin") ;;
        obsidian) prod_pkgs+=("obsidian") ;;
        markitdown) prod_pkgs+=("markitdown-bin") ;;
        gallery_dl) prod_pkgs+=("gallery-dl") ;;
        ani_cli) prod_pkgs+=("ani-cli") ;;
        advcpmv) prod_pkgs+=("advcpmv") ;;
        libreoffice) prod_pkgs+=("libreoffice-fresh" "hunspell-en_us") ;;
        esac
    done

    if [ "$need_thorium" = true ]; then
        prod_pkgs+=("$(thorium_pkg)")
    fi

    if [ ${#prod_pkgs[@]} -gt 0 ]; then
        "$aur" -S --needed --noconfirm "${prod_pkgs[@]}" || return 1
    fi

    if [ "$need_thorium" = true ]; then
        local desk
        desk="$(basename "$(ls /usr/share/applications/thorium-browser*.desktop 2>/dev/null | head -n1)" 2>/dev/null || true)"
        if [ -n "$desk" ] && command -v xdg-settings &>/dev/null; then
            log "Setting $desk as the default browser..."
            xdg-settings set default-web-browser "$desk" 2>/dev/null || true
        fi
    fi
}

step_arch_services_shell() {
    if [ "${DRY_RUN_MODE:-false}" = true ]; then return 0; fi
    sudo systemctl enable --now --no-block rtkit-daemon.service 2>/dev/null || true
    sudo systemctl enable --now --no-block systemd-timesyncd.service 2>/dev/null || true
    if systemctl --user show-environment >/dev/null 2>&1; then
        for s in xdg-desktop-portal.service xdg-desktop-portal-gtk.service; do
            if systemctl --user list-unit-files "$s" 2>/dev/null | grep -q "$s"; then
                systemctl --user start --no-block "$s" 2>/dev/null || true
            fi
        done
    fi
    local zsh_bin target_user current_shell
    zsh_bin="$(command -v zsh 2>/dev/null || echo '')"
    target_user="${SYS_USER:-${SUDO_USER:-${USER:-$(id -un)}}}"
    current_shell="$(getent passwd "$target_user" 2>/dev/null | cut -d: -f7)"
    if [ -n "$zsh_bin" ] && [ -n "$target_user" ] && [ "$current_shell" != "$zsh_bin" ]; then
        # Pre-create ~/.zshrc so the first zsh login does not open the zsh-newuser-install wizard
        local user_home
        user_home="$(getent passwd "$target_user" 2>/dev/null | cut -d: -f6)"
        if [ -n "$user_home" ] && [ -d "$user_home" ] && [ ! -e "$user_home/.zshrc" ]; then
            if [ "$(id -un)" = "$target_user" ]; then
                touch "$user_home/.zshrc"
            else
                sudo -u "$target_user" touch "$user_home/.zshrc" 2>/dev/null || true
            fi
        fi
        if [ "$(realpath "$current_shell" 2>/dev/null)" != "$(realpath "$zsh_bin" 2>/dev/null)" ]; then
            sudo usermod -s "$zsh_bin" "$target_user" 2>/dev/null || chsh -s "$zsh_bin" "$target_user" </dev/null 2>/dev/null || true
        fi
    fi
}

arch_needs_aur() {
    # gaming.sh installs AUR packages (dxvk-gplasync-bin, lib32 extras)
    if [ "${CFG_GAMING:-false}" = true ]; then
        return 0
    fi

    # virtualbox.sh installs virtualbox-ext-oracle from AUR by default
    if [ "${CFG_VIRTUALBOX:-false}" = true ]; then
        return 0
    fi

    # If any coding tools requiring AUR are selected
    if [ "${CFG_CODING:-false}" = true ] && [ -n "${CFG_CODING_TOOLS+x}" ] && [ ${#CFG_CODING_TOOLS[@]} -gt 0 ]; then
        local tool
        for tool in "${CFG_CODING_TOOLS[@]}"; do
            case "$tool" in
            vscode | cursor | claude_code | android_studio | flutter | antigravity) return 0 ;;
            esac
        done
    fi

    # If any productivity apps are selected (all are AUR in Arch)
    if [ "${CFG_PRODUCTIVITY:-false}" = true ] && [ -n "${CFG_PROD_APPS+x}" ] && [ ${#CFG_PROD_APPS[@]} -gt 0 ]; then
        return 0
    fi

    return 1
}

build_plan_arch() {
    local distro_dir="${SCRIPT_DIR:-.}/arch"

    # Register managed apps for append_extra_scripts
    plan_managed_app "docker"
    plan_managed_app "gaming"
    plan_managed_app "paru"
    plan_managed_app "yay"
    plan_managed_app "flutter"
    plan_managed_app "burp"
    plan_managed_app "xdm"
    plan_managed_app "uscreen"
    plan_managed_app "craft"
    plan_managed_app "ai-agents"
    plan_managed_app "davinci-resolve"

    if [ "${CFG_MIRRORS:-false}" = true ]; then
        plan_add "Optimize Mirrorlist (Reflector)" step_arch_mirrors
    fi

    plan_add "Install Arch Base Packages & Utilities" step_arch_base_pkgs

    local effective_aur="${CFG_AUR:-none}"
    if [ "$effective_aur" = "none" ] && arch_needs_aur; then
        effective_aur="paru"
    fi

    if [ "$effective_aur" = "both" ]; then
        if [ -f "$distro_dir/apps/paru.sh" ]; then
            plan_add "Install Paru AUR Helper (arch/apps/paru.sh)" run_module "arch/apps/paru.sh"
        fi
        if [ -f "$distro_dir/apps/yay.sh" ]; then
            plan_add "Install Yay AUR Helper (arch/apps/yay.sh)" run_module "arch/apps/yay.sh"
        fi
    elif [ "$effective_aur" = "paru" ]; then
        plan_add "Install Paru AUR Helper (arch/apps/paru.sh)" step_arch_aur_helper "paru"
    elif [ "$effective_aur" = "yay" ]; then
        plan_add "Install Yay AUR Helper (arch/apps/yay.sh)" step_arch_aur_helper "yay"
    fi

    if [ "$effective_aur" != "none" ]; then
        plan_add "Install ansifilter (AUR, for tmux-logging)" step_arch_ansifilter
    fi

    if [ "${CFG_AMD_GPU:-false}" = true ] && [ -f "$distro_dir/hardware/gpu/amd.sh" ]; then
        if [ "${CFG_AMD_PRO:-false}" = true ]; then
            plan_add "AMD CPU/GPU Drivers & P-State Optimization (arch/hardware/gpu/amd.sh)" run_module "arch/hardware/gpu/amd.sh" "--pro"
        else
            plan_add "AMD CPU/GPU Drivers & P-State Optimization (arch/hardware/gpu/amd.sh)" run_module "arch/hardware/gpu/amd.sh"
        fi
    fi

    if [ "${CFG_INTEL_GPU:-false}" = true ] && [ -f "$distro_dir/hardware/gpu/intel.sh" ]; then
        plan_add "Intel CPU/GPU Drivers (arch/hardware/gpu/intel.sh)" run_module "arch/hardware/gpu/intel.sh"
    fi

    if [ "${CFG_NVIDIA_GPU:-false}" = true ] && [ -f "$distro_dir/hardware/gpu/nvidia.sh" ]; then
        plan_add "NVIDIA GPU Drivers (arch/hardware/gpu/nvidia.sh)" run_module "arch/hardware/gpu/nvidia.sh"
    fi

    if [ "${CFG_ASUS:-false}" = true ] && [ -f "$distro_dir/hardware/asus.sh" ]; then
        plan_add "Configure ASUS ROG & Power Tooling (arch/hardware/asus.sh)" run_module "arch/hardware/asus.sh" "${CFG_ASUS_LIMIT:-85}"
    fi

    if [ "${CFG_DESKTOP:-none}" = "kde" ] && [ -f "$distro_dir/desktop/kde.sh" ]; then
        plan_add "Install KDE Plasma Desktop (arch/desktop/kde.sh)" run_module "arch/desktop/kde.sh"
    elif [ "${CFG_DESKTOP:-none}" = "i3" ] && [ -f "$distro_dir/desktop/tiling.sh" ]; then
        plan_add "Install i3 Tiling Window Manager (arch/desktop/tiling.sh i3)" run_module "arch/desktop/tiling.sh" "i3"
    elif [ "${CFG_DESKTOP:-none}" = "bspwm" ] && [ -f "$distro_dir/desktop/tiling.sh" ]; then
        plan_add "Install BSPWM Tiling Window Manager (arch/desktop/tiling.sh bspwm)" run_module "arch/desktop/tiling.sh" "bspwm"
    elif [ "${CFG_DESKTOP:-none}" = "tiling" ] || [ "${CFG_DESKTOP:-none}" = "both" ]; then
        if [ -f "$distro_dir/desktop/tiling.sh" ]; then
            plan_add "Install X11 Tiling Window Managers (arch/desktop/tiling.sh both)" run_module "arch/desktop/tiling.sh" "both"
        fi
    fi

    # tiling.sh configures the touchpad itself; run it separately for every other desktop
    case "${CFG_DESKTOP:-none}" in
    i3 | bspwm | tiling | both) ;;
    *)
        if [ "${CFG_TOUCHPAD:-false}" = true ] && [ -f "$distro_dir/hardware/touchpad.sh" ]; then
            plan_add "Configure Touchpad (arch/hardware/touchpad.sh)" run_module "arch/hardware/touchpad.sh"
        fi
        ;;
    esac

    if [ "${CFG_KVM:-false}" = true ] && [ -f "$distro_dir/virt/kvm-qemu.sh" ]; then
        plan_add "Setup KVM, QEMU & virt-manager (arch/virt/kvm-qemu.sh)" run_module "arch/virt/kvm-qemu.sh"
    fi

    if [ "${CFG_VMWARE:-false}" = true ] && [ -f "$distro_dir/virt/vmware-workstation.sh" ]; then
        plan_add "Install VMware Workstation (arch/virt/vmware-workstation.sh)" run_module "arch/virt/vmware-workstation.sh"
    fi

    if [ "${CFG_VIRTUALBOX:-false}" = true ] && [ -f "$distro_dir/virt/virtualbox.sh" ]; then
        plan_add "Install VirtualBox (arch/virt/virtualbox.sh)" run_module "arch/virt/virtualbox.sh"
    fi

    if [ "${CFG_DOCKER:-false}" = true ] && [ -f "$distro_dir/apps/docker.sh" ]; then
        plan_add "Install Docker Engine & Buildx (arch/apps/docker.sh)" run_module "arch/apps/docker.sh"
    fi

    local -a coding_tools=()
    if [ -n "${CFG_CODING_TOOLS+x}" ]; then
        coding_tools=("${CFG_CODING_TOOLS[@]}")
    fi
    if [ "${CFG_CODING:-false}" = true ] && [ ${#coding_tools[@]} -gt 0 ]; then
        plan_add "Install Developer & Coding Suite (${#coding_tools[@]} tools)" step_arch_coding
    fi

    local -a burp_args=(--skip-launch)
    if [ "${CFG_SECURITY_BURP:-false}" = true ] && [ -f "$distro_dir/apps/burp/install.sh" ]; then
        plan_add "Setup Burp Suite Professional (arch/apps/burp/install.sh)" run_module "arch/apps/burp/install.sh" "${burp_args[@]}"
    fi

    if [ "${CFG_GAMING:-false}" = true ] && [ -f "$distro_dir/apps/gaming.sh" ]; then
        plan_add "Setup Gaming Stack (arch/apps/gaming.sh)" run_module "arch/apps/gaming.sh"
    fi

    if [ "${CFG_AIML:-false}" = true ]; then
        plan_add "Install ROCm & AI/ML Acceleration Suite" step_arch_aiml
    fi

    local -a prod_apps=()
    if [ -n "${CFG_PROD_APPS+x}" ]; then
        prod_apps=("${CFG_PROD_APPS[@]}")
    fi
    if [ "${CFG_PRODUCTIVITY:-false}" = true ] && [ ${#prod_apps[@]} -gt 0 ]; then
        plan_add "Install Essential AUR Productivity Tools (${#prod_apps[@]} apps)" step_arch_prod_apps

        local has_xdm=false has_uscreen=false p
        for p in "${prod_apps[@]}"; do
            if [ "$p" = "xdm" ]; then
                has_xdm=true
            elif [ "$p" = "uscreen" ]; then
                has_uscreen=true
            fi
        done
        if [ "$has_xdm" = true ] && [ -f "$distro_dir/apps/xdm.sh" ]; then
            plan_add "Install XDM Download Manager (arch/apps/xdm.sh)" run_module "arch/apps/xdm.sh"
        fi
        if [ "$has_uscreen" = true ] && [ -f "$distro_dir/apps/uscreen.sh" ]; then
            plan_add "Install UScreen USB Second Display (arch/apps/uscreen.sh)" run_module "arch/apps/uscreen.sh"
        fi
    fi

    if [ "${CFG_CRAFT:-false}" = true ] && [ -f "$distro_dir/apps/craft.sh" ]; then
        plan_add "Install ArtCraft Suite (wordcraft, gridcraft, deckcraft, photocraft, filmcraft)" run_module "arch/apps/craft.sh"
    fi

    if [ "${CFG_AI_AGENTS:-false}" = true ] && [ -f "$distro_dir/apps/ai-agents.sh" ]; then
        plan_add "Install AI Coding Agents (arch/apps/ai-agents.sh)" run_module "arch/apps/ai-agents.sh"
    fi
    if [ "${CFG_DAVINCI:-false}" = true ] && [ -f "$distro_dir/apps/davinci-resolve.sh" ]; then
        plan_add "Install DaVinci Resolve (arch/apps/davinci-resolve.sh)" run_module "arch/apps/davinci-resolve.sh"
    fi

    append_extra_scripts "$distro_dir" "arch"

    plan_add "Configure Services & Default Shell" step_arch_services_shell
}
