# Test this Just file: /usr/bin/just --justfile files/justfiles/thermald_power_limit.just --choose
# Justfile for the thermald adaptive power limit (Issue #122 follow-up)
#
# Fedora (and therefore Aurora/KompassOS) starts thermald with --adaptive.
# In that mode thermald applies the firmware's DPTF power policy through
# intel-rapl-mmio. On some laptops (seen on a Dell XPS 14 9440, Meteor Lake,
# while on AC power) this sets the long-term CPU limit (PL1) to ~12 W and the
# cores drop to 400 MHz under load, starving the GPU in games.
#
# The image default is left untouched. This recipe only changes the local
# system on request and can always restore the default.

# Show or change the thermald adaptive power limit (temporary off, permanent off, default)
[group('Hardware')]
configure-thermald ACTION="":
    #!/usr/bin/env bash
    set -euo pipefail
    source /usr/lib/ujust/ujust.sh

    UNIT=thermald.service
    VENDOR_UNIT=/usr/lib/systemd/system/thermald.service
    DROPIN_DIR=/etc/systemd/system/thermald.service.d
    DROPIN="${DROPIN_DIR}/50-kompassos-no-adaptive.conf"

    if [ ! -f "$VENDOR_UNIT" ]; then
        echo "${red}thermald is not installed on this system; nothing to do.${normal}"
        exit 0
    fi

    pl1() {
        # Print the long-term power limit (PL1) of a RAPL zone in watts
        local zone="/sys/class/powercap/$1"
        if [ -r "${zone}/constraint_0_power_limit_uw" ]; then
            echo "$(( $(cat "${zone}/constraint_0_power_limit_uw") / 1000000 )) W"
        else
            echo "n/a"
        fi
    }

    show_status() {
        echo "${blue}thermald status${normal}"
        echo "  Service:            $(systemctl is-active "$UNIT" 2>/dev/null || true) ($(systemctl is-enabled "$UNIT" 2>/dev/null || true))"
        if [ -f "$DROPIN" ]; then
            echo "  Mode:               ${yellow}without --adaptive (KompassOS override active)${normal}"
        else
            echo "  Mode:               default (--adaptive, firmware DPTF power policy)"
        fi
        echo "  PL1 intel-rapl:     $(pl1 intel-rapl:0)"
        echo "  PL1 intel-rapl-mmio: $(pl1 intel-rapl-mmio:0)"
        echo "  AC power:           $(cat /sys/class/power_supply/A*/online 2>/dev/null | head -1 | sed 's/1/connected/;s/0/not connected/' || echo unknown)"
        echo ""
        echo "The lowest PL1 wins. A PL1 around 10-15 W on AC usually means the"
        echo "adaptive policy is throttling the CPU (cores at ~400 MHz under load)."
    }

    if [ -z "{{ ACTION }}" ]; then
        show_status
        echo ""
        CHOICE=$(gum choose --header "What do you want to do?" \
            "Status only" \
            "Temporarily off (stop thermald until next reboot)" \
            "Permanently off (run thermald without --adaptive)" \
            "Back to default (restore --adaptive)")
    else
        CHOICE="{{ ACTION }}"
    fi

    case "$CHOICE" in
        "Status only"|status)
            [ -n "{{ ACTION }}" ] && show_status
            exit 0
            ;;
        "Temporarily off"*|temporary)
            echo "${yellow}Stopping thermald until the next reboot.${normal}"
            echo "- On exit thermald restores the firmware power limits"
            echo "- There is no thermald thermal management until reboot; the CPU"
            echo "  still protects itself at its maximum temperature"
            echo ""
            if ! gum confirm "Stop thermald now?"; then exit 0; fi
            sudo systemctl stop "$UNIT"
            ;;
        "Permanently off"*|permanent)
            echo "${yellow}Running thermald without --adaptive.${normal}"
            echo "- thermald keeps its thermal-zone control"
            echo "- The firmware DPTF power policy (e.g. a low PL1 on AC) is no longer applied"
            echo "- This also drops firmware limits for battery and chassis temperature:"
            echo "  the laptop may run hotter and louder under load"
            echo "- Survives reboots and image updates; undo with 'Back to default'"
            echo ""
            if ! gum confirm "Disable the adaptive power policy permanently?"; then exit 0; fi
            # Build the override from the vendor unit so future flag changes are kept
            ORIG_EXEC=$(grep -m1 '^ExecStart=' "$VENDOR_UNIT" | cut -d= -f2-)
            NEW_EXEC=$(printf '%s\n' "$ORIG_EXEC" | sed 's/[[:space:]]--adaptive\b//g')
            if [ "$ORIG_EXEC" = "$NEW_EXEC" ]; then
                echo "${yellow}The vendor unit does not use --adaptive; no override needed.${normal}"
                exit 0
            fi
            sudo mkdir -p "$DROPIN_DIR"
            printf '%s\n' \
                '# KompassOS: run thermald without --adaptive (ujust configure-thermald)' \
                '[Service]' \
                'ExecStart=' \
                "ExecStart=${NEW_EXEC}" \
                | sudo tee "$DROPIN" >/dev/null
            sudo systemctl daemon-reload
            # A stop/start lets thermald restore the firmware limits before the new mode starts
            sudo systemctl restart "$UNIT"
            ;;
        "Back to default"*|default)
            echo "${blue}Restoring the default thermald configuration...${normal}"
            if [ -f "$DROPIN" ]; then
                sudo rm -f "$DROPIN"
                sudo rmdir --ignore-fail-on-non-empty "$DROPIN_DIR" 2>/dev/null || true
                sudo systemctl daemon-reload
            fi
            if systemctl is-enabled --quiet "$UNIT" 2>/dev/null; then
                sudo systemctl restart "$UNIT"
            else
                echo "${yellow}thermald is not enabled on this system; leaving it stopped.${normal}"
            fi
            ;;
        *)
            echo "${red}Unknown action '${CHOICE}'. Use: status, temporary, permanent or default.${normal}"
            exit 1
            ;;
    esac

    echo ""
    sleep 2
    show_status
