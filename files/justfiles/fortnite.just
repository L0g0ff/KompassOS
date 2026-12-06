# Test this Just file: /usr/bin/just --justfile files/justfiles/fortnite.just --choose
# Fortnite on KompassOS with the Epic Games Launcher for Linux (issue #122)
#
# EasyAntiCheat on Linux only allows play on a locked-down boot chain:
# Secure Boot with only well-known MOKs, TPM 2.0 with measured boot, signed
# modules, lockdown=integrity, kexec disabled and the IOMMU in translated mode.
# fortnite-check shows what is missing, fortnite-setup applies it and
# fortnite-undo reverts everything except removed MOKs.

# Check whether this system meets the Fortnite / EasyAntiCheat requirements
[group('Games')]
fortnite-check:
    #!/usr/bin/env bash
    set -uo pipefail
    source /usr/lib/ujust/ujust.sh

    FAIL=0
    ok()   { echo "  ${green}PASS${normal} $1"; }
    bad()  { echo "  ${red}FAIL${normal} $1"; FAIL=$((FAIL + 1)); }
    warn() { echo "  ${yellow}WARN${normal} $1"; }
    CMDLINE=" $(cat /proc/cmdline) "
    karg() { [[ "$CMDLINE" == *" $1 "* ]]; }

    echo "${blue}Fortnite / EasyAntiCheat readiness${normal}"
    if [[ "$(uname -r)" == *surface* ]] || rpm -q kernel-surface >/dev/null 2>&1; then
        warn "Surface image is not supported: its kernel needs a MOK that EasyAntiCheat rejects (setup and undo are disabled)"
    fi

    [[ "$(mokutil --sb-state 2>/dev/null)" == *'SecureBoot enabled'* ]] \
        && ok "Secure Boot enabled" || bad "Secure Boot disabled (enable it in the firmware setup)"
    [ "$(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null)" = 2 ] \
        && ok "TPM 2.0" || bad "No TPM 2.0 (enable TPM/PTT in the firmware setup)"
    [ -e /sys/kernel/security/tpm0/binary_bios_measurements ] \
        && ok "Measured boot" || bad "No TPM measured boot log"

    UNKNOWN=$(mokutil --list-enrolled 2>/dev/null | sed -n 's/.*Subject:.*CN=\([^,/]*\).*/\1/p' \
        | grep -vxE 'fedoraca|ublue kernel' | paste -sd, -)
    [ -z "$UNKNOWN" ] && ok "Only well-known MOKs enrolled" || bad "Extra MOKs enrolled: ${UNKNOWN} (fortnite-setup can remove them)"

    (( $(cat /proc/sys/kernel/tainted) & 8192 )) \
        && bad "Unsigned kernel module loaded" || ok "All kernel modules signed"
    grep -q '\[integrity\]' /sys/kernel/security/lockdown 2>/dev/null && karg lockdown=integrity \
        && ok "Lockdown integrity" || bad "Lockdown integrity (karg lockdown=integrity)"
    [ "$(cat /proc/sys/kernel/kexec_load_disabled)" = 1 ] && karg sysctl.kernel.kexec_load_disabled=1 \
        && ok "kexec disabled" || bad "kexec enabled (karg sysctl.kernel.kexec_load_disabled=1)"
    IOMMU_OK=1
    ls /sys/class/iommu/* >/dev/null 2>&1 && karg iommu.passthrough=0 || IOMMU_OK=0
    grep -q GenuineIntel /proc/cpuinfo && ! karg intel_iommu=on && IOMMU_OK=0
    [ "$IOMMU_OK" = 1 ] && ok "IOMMU translated" || bad "IOMMU (kargs iommu.passthrough=0 and on Intel intel_iommu=on)"
    grep -qw bpf /sys/kernel/security/lsm && ok "BPF LSM active" || bad "BPF LSM not active"

    echo ""
    echo "${blue}Notes${normal}"
    [ -f /etc/modprobe.d/kompassos-ipu-bridge-hm1092.conf ] \
        && warn "HM1092 webcam fix is active: it needs the KompassOS MOK, which EAC rejects"
    [ -f /etc/systemd/system/thermald.service.d/50-kompassos-no-adaptive.conf ] || {
        warn "Stutter, ~400 MHz CPU or crashes in game? thermald --adaptive can cap the CPU at ~12 W on some laptops."
        echo "       Check and fix with: ${blue}ujust configure-thermald${normal}"
    }
    if flatpak info com.epicgames.launcher >/dev/null 2>&1; then
        ok "Epic Games Launcher installed (Flatpak)"
    elif [ -n "$(find "$HOME/Applications" "$HOME/AppImages" -maxdepth 1 -iname '*epic*.appimage' 2>/dev/null)" ]; then
        ok "Epic Games Launcher installed (AppImage)"
    else
        warn "Epic Games Launcher not found (fortnite-setup offers to install it)"
    fi

    echo ""
    if [ "$FAIL" = 0 ]; then
        echo "${green}Ready for Fortnite.${normal}"
    else
        echo "${red}${FAIL} check(s) failed.${normal} Run ${blue}ujust fortnite-setup${normal} (a reboot may be pending)."
    fi

# Prepare KompassOS for Fortnite: kernel arguments, MOK cleanup and the Epic Games Launcher
[group('Games')]
fortnite-setup: fortnite-check
    #!/usr/bin/env bash
    set -euo pipefail
    source /usr/lib/ujust/ujust.sh

    EPIC_INFO=https://www.epicgames.com/help/c-36624475/c-Trending_0/linuxepic-games-launcher-a25229647

    # The Surface kernel is signed with its own MOK: removing it breaks booting
    if [[ "$(uname -r)" == *surface* ]] || rpm -q kernel-surface >/dev/null 2>&1; then
        echo ""
        echo "${red}Fortnite is not supported on the Surface image.${normal} Its kernel needs a MOK that"
        echo "EasyAntiCheat rejects, and removing that MOK breaks the system. Nothing was changed."
        exit 1
    fi

    # Work out what is missing before changing anything
    WANT="sysctl.kernel.kexec_load_disabled=1 iommu.passthrough=0 lockdown=integrity"
    grep -q GenuineIntel /proc/cpuinfo && WANT="$WANT intel_iommu=on"
    CURRENT=" $(rpm-ostree kargs) "
    MISSING=""
    for k in $WANT; do [[ "$CURRENT" == *" $k "* ]] || MISSING="$MISSING $k"; done

    TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
    (cd "$TMP" && mokutil --export >/dev/null 2>&1) || true
    declare -A KEYS=()
    for f in "$TMP"/MOK-*.der; do
        [ -e "$f" ] || continue
        CN=$(openssl x509 -inform der -in "$f" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= *//p')
        [[ "$CN" =~ ^(fedoraca|ublue\ kernel)$ ]] || KEYS["$CN ($(basename "$f"))"]="$f"
    done

    LAUNCHER=1
    flatpak info com.epicgames.launcher >/dev/null 2>&1 \
        || [ -n "$(find "$HOME/Applications" "$HOME/AppImages" -maxdepth 1 -iname '*epic*.appimage' 2>/dev/null)" ] \
        || LAUNCHER=0

    echo ""
    echo "${blue}fortnite-setup will:${normal}"
    [ -n "$MISSING" ] && echo "  - add kernel arguments:${MISSING} (sudo, rpm-ostree, reboot needed)"
    if [ "${#KEYS[@]}" -gt 0 ]; then
        echo "  - let you remove extra MOKs: $(printf '%s, ' "${!KEYS[@]}" | sed 's/, $//')"
        echo "    (sudo, one-time password, confirm in MokManager on the next boot; cannot be undone here)"
    fi
    [ "$LAUNCHER" = 0 ] && echo "  - offer to install the Epic Games Launcher (Flatpak or AppImage with Gear Lever)"
    if [ -z "$MISSING" ] && [ "${#KEYS[@]}" = 0 ] && [ "$LAUNCHER" = 1 ]; then
        echo "  nothing, this system is already set up."
        exit 0
    fi
    echo ""
    gum confirm "Continue?" || exit 0
    REBOOT=0

    # 1. Kernel arguments
    if [ -n "$MISSING" ]; then
        ARGS=(); for k in $MISSING; do ARGS+=("--append-if-missing=$k"); done
        sudo rpm-ostree kargs "${ARGS[@]}"
        REBOOT=1
    fi

    # 2. MOKs: EAC only accepts the Fedora and Universal Blue keys
    MOK=0
    if [ "${#KEYS[@]}" -gt 0 ]; then
        echo ""
        echo "${yellow}Removing the KompassOS key disables the HM1092 webcam fix (IPU6 webcam on kernel 7.3+).${normal}"
        mapfile -t PICK < <(gum choose --no-limit --header "Select the MOKs to remove (space to select)" "${!KEYS[@]}")
        if [ "${#PICK[@]}" -gt 0 ]; then
            DEL=(); for p in "${PICK[@]}"; do DEL+=("${KEYS[$p]}"); done
            echo "Choose a one-time password; MokManager asks for it on the next boot."
            sudo mokutil --delete "${DEL[@]}"
            # MokManager otherwise skips the request after 10 seconds
            sudo mokutil --timeout -1
            if [[ "${PICK[*]}" == *KompassOS* ]]; then
                sudo rm -f /etc/modprobe.d/kompassos-ipu-bridge-hm1092.conf
            fi
            REBOOT=1; MOK=1
        fi
    fi

    # 3. Epic Games Launcher: Flatpak from Flathub, or Epic's AppImage managed by Gear Lever
    if [ "$LAUNCHER" = 0 ]; then
        echo ""
        CHOICE=$(gum choose --header "Install the Epic Games Launcher?" \
            "Flatpak (Flathub)" "AppImage from Epic (managed with Gear Lever)" "Skip")
        case "$CHOICE" in
            Flatpak*)
                flatpak install -y flathub com.epicgames.launcher
                ;;
            AppImage*)
                flatpak info it.mijorus.gearlever >/dev/null 2>&1 || flatpak install -y flathub it.mijorus.gearlever
                echo "Download the Linux AppImage from Epic and open it with Gear Lever:"
                echo "  ${blue}${EPIC_INFO}${normal}"
                xdg-open "$EPIC_INFO" >/dev/null 2>&1 || true
                ;;
        esac
    fi

    echo ""
    echo "${yellow}Stutter, a CPU stuck at ~400 MHz or crashes during a match?${normal}"
    echo "thermald --adaptive can cap the CPU at ~12 W on some laptops: ${blue}ujust configure-thermald${normal}"
    if [ "$REBOOT" = 1 ]; then
        echo ""
        echo "${red}Reboot to apply the changes.${normal}"
        [ "$MOK" = 1 ] && echo "On the blue MokManager screen: Delete MOK > Continue > Yes > password > Reboot."
        echo "Afterwards check with: ${blue}ujust fortnite-check${normal}"
    fi

# Undo fortnite-setup: remove the Fortnite kernel arguments (launcher, game data and MOKs are kept)
[group('Games')]
fortnite-undo:
    #!/usr/bin/env bash
    set -euo pipefail
    source /usr/lib/ujust/ujust.sh

    if [[ "$(uname -r)" == *surface* ]] || rpm -q kernel-surface >/dev/null 2>&1; then
        echo "${red}Fortnite is not supported on the Surface image.${normal} Nothing was changed."
        exit 1
    fi

    # Based on the current system state, however the arguments were set
    CURRENT=" $(rpm-ostree kargs) "
    PRESENT=""
    for k in sysctl.kernel.kexec_load_disabled=1 iommu.passthrough=0 lockdown=integrity intel_iommu=on; do
        [[ "$CURRENT" == *" $k "* ]] && PRESENT="$PRESENT $k"
    done
    if [ -z "$PRESENT" ]; then
        echo "No Fortnite kernel arguments are set; nothing to undo."
        exit 0
    fi

    echo "${red}Warning:${normal} after this Fortnite (EasyAntiCheat) will no longer start."
    echo "${blue}fortnite-undo will:${normal}"
    echo "  - remove kernel arguments:${PRESENT} (sudo, rpm-ostree, reboot needed)"
    echo "    note: intel_iommu=on / iommu.passthrough=0 may also be used for other things, such as VFIO"
    echo "  - keep the Epic Games Launcher, game data and the MOK list"
    echo ""
    gum confirm --default=false "Remove the Fortnite kernel arguments?" || exit 0

    ARGS=(); for k in $PRESENT; do ARGS+=("--delete-if-present=$k"); done
    sudo rpm-ostree kargs "${ARGS[@]}"
    echo "${red}Reboot to apply.${normal}"
    echo ""
    echo "Removed MOKs are not re-enrolled. To restore related KompassOS defaults:"
    echo "  HM1092 webcam fix:  ${blue}ujust enable-webcam-hm1092-fix${normal}"
    echo "  thermald default:   ${blue}ujust configure-thermald default${normal}"
