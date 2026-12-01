#!/bin/bash
# test-hid-msi.sh — MSI Claw HID driver attribute test
# Run from ~ as any user. Re-executes itself under sudo if not already root.
#
# Device paths increment on each USB re-enumeration caused by gamepad_mode
# switching. The LED classdev path is stable; its device/ symlink is used
# to reach the HID device attributes which may have moved.
#
# The suite runs once per mode listed in --modes (default "xinput dinput").
# Each pass switches gamepad_mode exactly once, at the start of the pass, so a
# two-mode run costs two USB re-enumerations. Every mode that needs coverage
# gets its own pass rather than extra swaps inside a pass. State is saved once
# at the start and restored once, after the last pass.
#
# Usage:
#   ./test-hid-msi.sh                              # xinput pass then dinput pass
#   ./test-hid-msi.sh --modes "xinput dinput desktop"
#   ./test-hid-msi.sh --suspend                    # adds suspend/resume RGB replay
#   ./test-hid-msi.sh --suspend --suspend-mode s2idle --suspend-secs 40
#   ./test-hid-msi.sh --race                       # concurrent RGB stores
#
# --race is only meaningful on a kernel built with CONFIG_KCSAN and
# CONFIG_PROVE_LOCKING. --suspend needs a wake source: the test is skipped when
# rtcwake is missing and the RTC wakealarm is not writable, and it fails loudly
# when the kernel does not actually enter a sleep state. Default mode is mem;
# try s2idle or freeze if mem is refused.

if [[ "$EUID" -ne 0 ]]; then
    exec sudo bash "$0" "$@"
fi

set -uo pipefail

# ── Options ──────────────────────────────────────────────────────────────────
MODES="xinput dinput"
RUN_SUSPEND=0
RUN_RACE=0
SUSPEND_MODE="mem"
SUSPEND_SECS=25

while [[ $# -gt 0 ]]; do
    case "$1" in
        --suspend) RUN_SUSPEND=1; shift ;;
        --race)    RUN_RACE=1; shift ;;
        --suspend-mode)
            if [[ $# -lt 2 ]]; then
                echo "--suspend-mode needs an argument: mem, s2idle or freeze"
                exit 2
            fi
            SUSPEND_MODE="$2"
            shift 2
            ;;
        --suspend-secs)
            if [[ $# -lt 2 ]]; then
                echo "--suspend-secs needs a number of seconds"
                exit 2
            fi
            SUSPEND_SECS="$2"
            shift 2
            ;;
        --modes)
            if [[ $# -lt 2 ]]; then
                echo "--modes needs an argument, e.g. --modes 'xinput dinput'"
                exit 2
            fi
            MODES="$2"
            shift 2
            ;;
        -h|--help) awk 'NR > 1 && /^#/ { print; next } !/^#/ { exit }' "$0"; exit 0 ;;
        *) echo "unknown option: $1"; exit 2 ;;
    esac
done

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

PASS=0
FAIL=0
SKIP=0

# Kernel output that must not count as a failure. The driver does not yet
# attribute a delayed generic 0x06 ACK to the command that produced it, so an
# extra commit ACK prints this line. It is fixed by a separate posting, not by
# this series, so it is expected rather than ignored.
# Override from the environment to tighten or loosen the list.
KNOWN_OK_RE="${KNOWN_OK_RE:-Got unexpected ACK from MCU, ignoring}"

# Anything matching this in a hid-msi line is a failure.
DMESG_BAD_RE="${DMESG_BAD_RE:-error|warn|fail|bug|oops|panic|null|invalid|unexpected|deprecated|lockdep|kcsan|circular|sleeping function|call trace}"

pass() { echo -e "${GREEN}PASS${NC} $*"; PASS=$((PASS + 1)); }
fail() { echo -e "${RED}FAIL${NC} $*"; FAIL=$((FAIL + 1)); }
skip() { echo -e "${YELLOW}SKIP${NC} $*"; SKIP=$((SKIP + 1)); }
note() { echo -e "${BLUE}NOTE${NC} $*"; }

# ── dmesg helpers ────────────────────────────────────────────────────────────
# mark() returns a wall-clock timestamp usable as a dmesg window start.
mark() { date --iso-8601=seconds 2>/dev/null || date; }

# dmesg_since <iso_timestamp> — kernel log since that time. Uses util-linux
# --since when supported and falls back to a string compare otherwise.
dmesg_since() {
    local since="$1"
    if dmesg --time-format iso --since "$since" >/dev/null 2>&1; then
        dmesg --time-format iso --since "$since" 2>/dev/null
    else
        dmesg --time-format iso 2>/dev/null | awk -v start="$since" '$1 >= start'
    fi
}

# check_dmesg_since <iso_timestamp> <section_label>
# Reports hid-msi kernel output since the timestamp. Lines matching
# KNOWN_OK_RE are reported separately and do not fail the run.
check_dmesg_since() {
    local since="$1" label="$2" hits known bad

    hits=$(dmesg_since "$since" | grep -iE "hid-msi|hid_msi" || true)
    [[ -z "$hits" ]] && { echo -e "  ${GREEN}No hid-msi kernel output during ${label}${NC}"; return; }

    known=$(echo "$hits" | grep -iE "$KNOWN_OK_RE" || true)
    bad=$(echo "$hits" | grep -ivE "$KNOWN_OK_RE" | grep -iE "$DMESG_BAD_RE" || true)

    if [[ -n "$known" ]]; then
        echo -e "  ${YELLOW}Expected hid-msi output during ${label}:${NC}"
        echo "$known" | while IFS= read -r line; do echo -e "  ${YELLOW}~~~${NC} $line"; done
    fi

    if [[ -n "$bad" ]]; then
        echo -e "  ${RED}Unexpected kernel messages during ${label}:${NC}"
        echo "$bad" | while IFS= read -r line; do echo -e "  ${RED}>>>${NC} $line"; done
        FAIL=$((FAIL + 1))
    else
        echo -e "  ${GREEN}No unexpected hid-msi errors or warnings during ${label}${NC}"
    fi
}

# pm_stat <counter> — a /sys/power/suspend_stats counter, without the newline.
pm_stat() { cat "/sys/power/suspend_stats/$1" 2>/dev/null | tr -d '\n'; }

# report_pm_state — everything the kernel exposes about why a suspend failed.
report_pm_state() {
    echo "    /sys/power/state:      $(tr '\n' ' ' < /sys/power/state 2>/dev/null)"
    echo "    /sys/power/mem_sleep:  $(tr '\n' ' ' < /sys/power/mem_sleep 2>/dev/null)"
    echo "    last_failed_errno:     $(pm_stat last_failed_errno)"
    echo "    last_failed_step:      $(pm_stat last_failed_step)"
    echo "    number_of_tries:       $(pm_stat number_of_tries)"
    echo "    success:               $(pm_stat success)"
}

# list_wakeup_sources — what could be waking the machine early.
list_wakeup_sources() {
    local files
    if [[ -e /proc/acpi/wakeup ]]; then
        echo "  ACPI wakeup devices marked *enabled:"
        awk '$2 == "*enabled" { print "    " $0 }' /proc/acpi/wakeup
        return
    fi
    files=$(find /sys/devices -maxdepth 6 -name wakeup -readable 2>/dev/null | head -400)
    if [[ -z "$files" ]]; then
        echo "    no readable power/wakeup attributes"
        return
    fi
    echo "  devices with wakeup sources enabled:"
    grep -l "enabled" $files 2>/dev/null | sed 's/^/    /' | head -20
}

# arm_rtc_wake <secs> — set the RTC wake alarm; writing 0 clears pending alarms.
arm_rtc_wake() {
    local secs="$1"
    if [[ ! -w /sys/class/rtc/rtc0/wakealarm ]]; then
        echo "cannot write /sys/class/rtc/rtc0/wakealarm"
        return 1
    fi
    echo 0 > /sys/class/rtc/rtc0/wakealarm 2> /dev/null
    echo "+${secs}" > /sys/class/rtc/rtc0/wakealarm 2> /dev/null
}

# suspend_via_systemd <secs> — suspend through systemd with an alarm armed first.
# rtcwake fails outright when its RTC alarm slot is busy, which is common on a
# desktop that already scheduled a wake, so this path needs to exist anyway.
suspend_via_systemd() {
    local secs="$1" rc
    if ! arm_rtc_wake "$secs"; then
        return 1
    fi
    systemctl suspend 2>&1
    rc=$?
    arm_rtc_wake 0 > /dev/null 2>&1 || true
    return "$rc"
}

# check_pm_dmesg <iso_timestamp> — power management output for that window.
check_pm_dmesg() {
    local since="$1" lines
    lines=$(dmesg_since "$since" | grep -iE "pm:|suspend|resume|wake|freez" | tail -25)
    if [[ -z "$lines" ]]; then
        echo -e "  ${YELLOW}No power management output in dmesg: the kernel likely never suspended${NC}"
        return
    fi
    echo "  Power management output:"
    echo "$lines" | while IFS= read -r l; do echo "    $l"; done
}

# ── Locate sysfs paths ────────────────────────────────────────────────────────
LED_BASE="/sys/class/leds/msi_claw:rgb:joystick_rings"

find_gamepad_dev() {
    # Resolve via the stable LED device symlink so re-enumeration doesn't
    # invalidate the path. Falls back to bus scan if LED isn't registered yet.
    if [[ -L "${LED_BASE}/device" ]]; then
        local hid_dev
        hid_dev=$(readlink -f "${LED_BASE}/device")
        # Walk up to the HID device which holds the gamepad attrs
        # The LED device parent is the HID device itself
        if [[ -f "${hid_dev}/gamepad_mode" ]]; then
            echo "${hid_dev}/"
            return
        fi
        # One level up in case device points to a sub-device
        hid_dev=$(dirname "$hid_dev")
        if [[ -f "${hid_dev}/gamepad_mode" ]]; then
            echo "${hid_dev}/"
            return
        fi
    fi

    # Fallback: scan HID bus
    for d in /sys/bus/hid/devices/*/; do
        [[ -f "${d}gamepad_mode" ]] && { echo "$d"; return; }
    done
    return 1
}

# The LED class device is unregistered and re-registered by a mode switch, so
# its path can briefly disappear.
find_led_dev() {
    [[ -d "$LED_BASE" ]] && { echo "${LED_BASE}/"; return; }
    for d in /sys/class/leds/*msi_claw*; do
        [[ -d "$d" ]] && { echo "$d/"; return; }
    done
    return 1
}

# Re-resolve both paths after a mode switch causes re-enumeration.
# Retries for up to $1 seconds (default 5).
refresh_devs() {
    local timeout="${1:-5}"
    local elapsed=0
    while (( elapsed < timeout )); do
        GAMEPAD_DEV=$(find_gamepad_dev 2>/dev/null || true)
        LED_DEV=$(find_led_dev 2>/dev/null || true)
        [[ -n "$GAMEPAD_DEV" && -n "$LED_DEV" ]] && return 0
        sleep 0.5
        elapsed=$((elapsed + 1))
    done
    echo -e "${RED}ERROR${NC}: Could not re-find sysfs after re-enumeration"
    return 1
}

# Re-resolve the gamepad path only (LED may legitimately be absent).
refresh_gamepad_dev() {
    local timeout="${1:-5}"
    local elapsed=0
    while (( elapsed < timeout )); do
        GAMEPAD_DEV=$(find_gamepad_dev 2>/dev/null || true)
        [[ -n "$GAMEPAD_DEV" ]] && return 0
        sleep 0.5
        elapsed=$((elapsed + 1))
    done
    echo -e "${RED}ERROR${NC}: Could not re-find gamepad sysfs after re-enumeration"
    return 1
}

# ── Helper: write then read-back ──────────────────────────────────────────────
# check_attr <path> <write_value> <expected_read> [delay_secs]
check_attr() {
    local path="$1" write_val="$2" expected="$3" delay="${4:-0}"

    if [[ ! -e "$path" ]]; then
        skip "$(basename "$path") — attribute not present"
        return
    fi

    echo -n "  Writing '${write_val}' to $(basename "$path") ... "
    if ! echo "$write_val" | tee "$path" > /dev/null 2>&1; then
        fail "write failed for '$write_val'"
        return
    fi

    [[ "$delay" != "0" ]] && sleep "$delay"

    local actual
    actual=$(cat "$path" 2>/dev/null | tr -d '\n')
    if [[ "$actual" == "$expected" ]]; then
        pass "'$actual'"
    else
        fail "expected '$expected', got '$actual'"
    fi
}

# ── Helper: verify read-only attr contains expected string ────────────────────
check_contains() {
    local path="$1" expected="$2"

    if [[ ! -e "$path" ]]; then
        skip "$(basename "$path") — attribute not present"
        return
    fi

    local actual
    actual=$(cat "$path" 2>/dev/null)
    if echo "$actual" | grep -qF "$expected"; then
        pass "$(basename "$path") contains '$expected'"
    else
        fail "$(basename "$path") missing '$expected' — got: $actual"
    fi
}

# switch_to_mode <mode> — set gamepad_mode and wait for re-enumeration.
switch_to_mode() {
    local mode="$1"

    if [[ "$(cat "${GAMEPAD_DEV}gamepad_mode" 2>/dev/null)" == "$mode" ]]; then
        echo "  already in '$mode'"
        return 0
    fi

    echo -n "  gamepad_mode -> '$mode' ... "
    if ! echo "$mode" | tee "${GAMEPAD_DEV}gamepad_mode" > /dev/null 2>&1; then
        fail "write failed"
        return 1
    fi
    sleep 3
    refresh_devs 8 || { fail "sysfs lost after mode switch"; return 1; }
    echo "done"
    return 0
}

# ══════════════════════════════════════════════════════════════════════════════
# One full pass of the suite. Called once per gamepad_mode.
# ══════════════════════════════════════════════════════════════════════════════
run_suite() {
    local pass_mode="$1"
    local MARK

    MARK=$(mark)

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== gamepad_mode ==="
    # The pass loop set this mode once before the pass began. A mode switch
    # costs a USB re-enumeration, so the suite does exactly one per pass and
    # covers other modes with their own pass: --modes "xinput dinput desktop".
    if [[ ! -e "${GAMEPAD_DEV}gamepad_mode" ]]; then
        skip "gamepad_mode — attribute not present"
    else
        actual=$(cat "${GAMEPAD_DEV}gamepad_mode" 2>/dev/null | tr -d '\n')
        if [[ "$actual" == "$pass_mode" ]]; then
            pass "device is in '$actual'"
        else
            fail "expected '$pass_mode', got '$actual'"
        fi
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== gamepad_mode_index (RO) ==="
    check_contains "${GAMEPAD_DEV}gamepad_mode_index" "xinput"
    check_contains "${GAMEPAD_DEV}gamepad_mode_index" "dinput"
    check_contains "${GAMEPAD_DEV}gamepad_mode_index" "desktop"
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== mkeys_function ==="
    for fn in disabled combination macro; do
        check_attr "${GAMEPAD_DEV}mkeys_function" "$fn" "$fn" 0.5
    done
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== mkeys_function_index (RO) ==="
    check_contains "${GAMEPAD_DEV}mkeys_function_index" "macro"
    check_contains "${GAMEPAD_DEV}mkeys_function_index" "disabled"
    check_contains "${GAMEPAD_DEV}mkeys_function_index" "combination"
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== button_m1 ==="
    if [[ -e "${GAMEPAD_DEV}button_m1" ]]; then
        check_attr "${GAMEPAD_DEV}button_m1" "BTN_SOUTH" "BTN_SOUTH" 0.5
        check_attr "${GAMEPAD_DEV}button_m1" "KEY_LEFTCTRL KEY_Z" "KEY_LEFTCTRL KEY_Z" 0.5
        # DISABLED (code 0xff) reads back as (not set) by design
        check_attr "${GAMEPAD_DEV}button_m1" "DISABLED" "(not set)" 0.5
        # Empty write also clears to (not set)
        echo -n "  Clearing button_m1 via empty write ... "
        echo "" | tee "${GAMEPAD_DEV}button_m1" > /dev/null 2>&1 || true
        sleep 0.5
        actual=$(cat "${GAMEPAD_DEV}button_m1" 2>/dev/null | tr -d '\n')
        [[ "$actual" == "(not set)" ]] && pass "'(not set)'" \
                                       || fail "expected '(not set)', got '$actual'"
    else
        skip "button_m1 — not present (firmware may not support bmap)"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== button_m2 ==="
    if [[ -e "${GAMEPAD_DEV}button_m2" ]]; then
        check_attr "${GAMEPAD_DEV}button_m2" "BTN_NORTH" "BTN_NORTH" 0.5
        check_attr "${GAMEPAD_DEV}button_m2" "KEY_LEFTALT KEY_F4" "KEY_LEFTALT KEY_F4" 0.5
        # DISABLED (code 0xff) reads back as (not set) by design
        check_attr "${GAMEPAD_DEV}button_m2" "DISABLED" "(not set)" 0.5
        echo -n "  Clearing button_m2 via empty write ... "
        echo "" | tee "${GAMEPAD_DEV}button_m2" > /dev/null 2>&1 || true
        sleep 0.5
        actual=$(cat "${GAMEPAD_DEV}button_m2" 2>/dev/null | tr -d '\n')
        [[ "$actual" == "(not set)" ]] && pass "'(not set)'" \
                                       || fail "expected '(not set)', got '$actual'"
    else
        skip "button_m2 — not present (firmware may not support bmap)"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== button_mapping_options (RO) ==="
    check_contains "${GAMEPAD_DEV}button_mapping_options" "BTN_SOUTH"
    check_contains "${GAMEPAD_DEV}button_mapping_options" "KEY_ESC"
    check_contains "${GAMEPAD_DEV}button_mapping_options" "DISABLED"
    check_contains "${GAMEPAD_DEV}button_mapping_options" "REL_WHEEL_UP"
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== rumble_intensity_left ==="
    if [[ -e "${GAMEPAD_DEV}rumble_intensity_left" ]]; then
        check_attr "${GAMEPAD_DEV}rumble_intensity_left" "0"   "0"   0.5
        check_attr "${GAMEPAD_DEV}rumble_intensity_left" "50"  "50"  0.5
        check_attr "${GAMEPAD_DEV}rumble_intensity_left" "100" "100" 0.5
    else
        skip "rumble_intensity_left — not present (firmware may not support rumble)"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== rumble_intensity_right ==="
    if [[ -e "${GAMEPAD_DEV}rumble_intensity_right" ]]; then
        check_attr "${GAMEPAD_DEV}rumble_intensity_right" "0"   "0"   0.5
        check_attr "${GAMEPAD_DEV}rumble_intensity_right" "75"  "75"  0.5
        check_attr "${GAMEPAD_DEV}rumble_intensity_right" "100" "100" 0.5
    else
        skip "rumble_intensity_right — not present (firmware may not support rumble)"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== rumble_intensity_range (RO) ==="
    check_contains "${GAMEPAD_DEV}rumble_intensity_range" "0-100"
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== apply (ROM commit) ==="
    # apply is the only path that commits the profile to MCU flash. Profile
    # writes must stay in the working copy without it.
    if [[ ! -e "${GAMEPAD_DEV}apply" ]]; then
        skip "apply — not present (driver has no explicit commit attribute)"
    else
        echo -n "  apply is write-only ... "
        if cat "${GAMEPAD_DEV}apply" >/dev/null 2>&1; then
            fail "attribute is readable"
        else
            pass "write-only as expected"
        fi

        echo -n "  apply=0 rejected ... "
        if echo "0" | tee "${GAMEPAD_DEV}apply" > /dev/null 2>&1; then
            fail "should have rejected '0'"
        else
            pass "correctly rejected"
        fi

        echo -n "  apply=bogus rejected ... "
        if echo "banana" | tee "${GAMEPAD_DEV}apply" > /dev/null 2>&1; then
            fail "should have rejected 'banana'"
        else
            pass "correctly rejected"
        fi

        echo -n "  apply=1 accepted ... "
        if echo "1" | tee "${GAMEPAD_DEV}apply" > /dev/null 2>&1; then
            pass "commit issued"
        else
            fail "write rejected"
        fi
        sleep 1
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== RGB: effect ==="
    if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}effect" ]]; then
        for effect in monocolor breathe chroma rainbow frostfire; do
            check_attr "${LED_DEV}effect" "$effect" "$effect" 0.5
        done
    else
        skip "effect — LED device not present"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== RGB: effect_index (RO) ==="
    if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}effect_index" ]]; then
        for effect in monocolor breathe chroma rainbow frostfire; do
            check_contains "${LED_DEV}effect_index" "$effect"
        done
    else
        skip "effect_index — LED device not present"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== RGB: enabled ==="
    if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}enabled" ]]; then
        check_attr "${LED_DEV}enabled" "false" "false" 0.5
        check_attr "${LED_DEV}enabled" "true"  "true"  0.5
    else
        skip "enabled — LED device not present"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== RGB: enabled_index (RO) ==="
    if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}enabled_index" ]]; then
        check_contains "${LED_DEV}enabled_index" "true"
        check_contains "${LED_DEV}enabled_index" "false"
    else
        skip "enabled_index — LED device not present"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== RGB: speed ==="
    if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}speed" ]]; then
        check_attr "${LED_DEV}speed" "0"  "0"  0.5
        check_attr "${LED_DEV}speed" "10" "10" 0.5
        check_attr "${LED_DEV}speed" "20" "20" 0.5
    else
        skip "speed — LED device not present"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== RGB: speed_range (RO) ==="
    if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}speed_range" ]]; then
        check_contains "${LED_DEV}speed_range" "0-20"
    else
        skip "speed_range — LED device not present"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== RGB: brightness (LED core) ==="
    if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}brightness" ]]; then
        check_attr "${LED_DEV}brightness" "50"  "50"  0.5
        check_attr "${LED_DEV}brightness" "100" "100" 0.5
        check_attr "${LED_DEV}brightness" "80"  "80"  0.5
    else
        skip "brightness — LED device not present"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== RGB: blink through led-core (brightness_set_blocking path) ==="
    # ledtrig-timer calls led_blink_set(), whose software fallback runs from a
    # timer and reaches the driver through led_set_brightness_nosleep(). This
    # is the path that requires brightness_set_blocking.
    if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}trigger" ]]; then
        local trig MARK_BLINK
        MARK_BLINK=$(mark)
        trig=$(cat "${LED_DEV}trigger" 2>/dev/null | tr '\n' ' ')

        if ! echo "$trig" | grep -qw "timer"; then
            skip "timer trigger unavailable (CONFIG_LEDS_TRIGGERS?)"
        else
            echo -n "  binding timer trigger ... "
            if echo "timer" | tee "${LED_DEV}trigger" > /dev/null 2>&1; then
                pass "bound"
            else
                fail "could not bind timer trigger"
            fi

            # delay_on/delay_off appear only while the timer trigger is active
            check_attr "${LED_DEV}delay_on" "200" "200" 0.2
            check_attr "${LED_DEV}delay_off" "200" "200" 0.2

            sleep 3

            echo -n "  unbinding trigger ... "
            if echo "none" | tee "${LED_DEV}trigger" > /dev/null 2>&1; then
                pass "released"
            else
                fail "could not release trigger"
            fi
            check_dmesg_since "$MARK_BLINK" "blink"
        fi
    else
        skip "trigger — LED device or CONFIG_LEDS_TRIGGERS not present"
    fi
    echo

    # ══════════════════════════════════════════════════════════════════════════
    if (( RUN_RACE )); then
        echo "=== RGB: concurrent stores (needs CONFIG_KCSAN / PROVE_LOCKING) ==="
        if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}speed" ]]; then
            local MARK_RACE i
            MARK_RACE=$(mark)
            for i in 1 2 3 4; do
                ( for n in $(seq 40); do echo $((n % 21)) > "${LED_DEV}speed"; done ) &
                ( for n in $(seq 40); do echo $((n * 6 % 255)) > "${LED_DEV}brightness"; done ) &
                ( for n in $(seq 40); do cat "${LED_DEV}effect" > /dev/null; cat "${LED_DEV}speed" > /dev/null; done ) &
            done
            wait
            pass "40 x 3 racing writers/readers completed"
            sleep 1
            check_dmesg_since "$MARK_RACE" "race"
        else
            skip "race — LED device not present"
        fi
        echo
    fi

    # ══════════════════════════════════════════════════════════════════════════
    echo "=== Boundary / rejection tests ==="

    echo -n "  gamepad_mode invalid value ... "
    if echo "invalid_mode" | tee "${GAMEPAD_DEV}gamepad_mode" > /dev/null 2>&1; then
        fail "should have rejected 'invalid_mode'"
    else
        pass "correctly rejected"
    fi

    if [[ -e "${GAMEPAD_DEV}rumble_intensity_left" ]]; then
        echo -n "  rumble_intensity_left out-of-range (101) ... "
        if echo "101" | tee "${GAMEPAD_DEV}rumble_intensity_left" > /dev/null 2>&1; then
            fail "should have rejected 101"
        else
            pass "correctly rejected"
        fi
    fi

    if [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}speed" ]]; then
        echo -n "  speed out-of-range (21) ... "
        if echo "21" | tee "${LED_DEV}speed" > /dev/null 2>&1; then
            fail "should have rejected 21"
        else
            pass "correctly rejected"
        fi
    fi

    if [[ -e "${GAMEPAD_DEV}button_m1" ]]; then
        echo -n "  button_m1 too many keys (6) ... "
        if echo "BTN_SOUTH BTN_NORTH BTN_EAST BTN_WEST BTN_TL BTN_TR" \
            | tee "${GAMEPAD_DEV}button_m1" > /dev/null 2>&1; then
            fail "should have rejected 6 keys"
        else
            pass "correctly rejected"
        fi

        echo -n "  button_m1 invalid key name ... "
        if echo "NOT_A_KEY" | tee "${GAMEPAD_DEV}button_m1" > /dev/null 2>&1; then
            fail "should have rejected 'NOT_A_KEY'"
        else
            pass "correctly rejected"
        fi
    fi

    echo -n "  reset with false ... "
    if echo "false" | tee "${GAMEPAD_DEV}reset" > /dev/null 2>&1; then
        fail "should have rejected 'false'"
    else
        pass "correctly rejected"
    fi
    echo

    check_dmesg_since "$MARK" "suite pass ($pass_mode)"
}

# Restore once, after every pass has run and the suspend test is done.
# The passes leave values dirty on purpose so the next pass starts from
# a device that was just written to.
restore_state() {
    echo "=== Restoring original state (once, after all passes) ==="

    # No-op when the device is already back in the saved mode.
    switch_to_mode "$ORIG_MODE" || true

    echo -n "  mkeys_function -> '$ORIG_MKEYS' ... "
    echo "$ORIG_MKEYS" | tee "${GAMEPAD_DEV}mkeys_function" > /dev/null 2>&1 || true
    sleep 0.5
    echo "done"

    if [[ -e "${GAMEPAD_DEV}button_m1" ]]; then
        echo -n "  button_m1 -> '$ORIG_M1' ... "
        if [[ "$ORIG_M1" == "(not set)" ]] || [[ -z "$ORIG_M1" ]]; then
            echo "" | tee "${GAMEPAD_DEV}button_m1" > /dev/null 2>&1 || true
        else
            echo "$ORIG_M1" | tee "${GAMEPAD_DEV}button_m1" > /dev/null 2>&1 || true
        fi
        sleep 0.5
        echo "done"
    fi

    if [[ -e "${GAMEPAD_DEV}button_m2" ]]; then
        echo -n "  button_m2 -> '$ORIG_M2' ... "
        if [[ "$ORIG_M2" == "(not set)" ]] || [[ -z "$ORIG_M2" ]]; then
            echo "" | tee "${GAMEPAD_DEV}button_m2" > /dev/null 2>&1 || true
        else
            echo "$ORIG_M2" | tee "${GAMEPAD_DEV}button_m2" > /dev/null 2>&1 || true
        fi
        sleep 0.5
        echo "done"
    fi

    if [[ -n "$ORIG_RUMBLE_L" ]] && [[ -e "${GAMEPAD_DEV}rumble_intensity_left" ]]; then
        echo -n "  rumble_intensity_left -> '$ORIG_RUMBLE_L' ... "
        echo "$ORIG_RUMBLE_L" | tee "${GAMEPAD_DEV}rumble_intensity_left" > /dev/null 2>&1 || true
        sleep 0.5
        echo "done"
    fi

    if [[ -n "$ORIG_RUMBLE_R" ]] && [[ -e "${GAMEPAD_DEV}rumble_intensity_right" ]]; then
        echo -n "  rumble_intensity_right -> '$ORIG_RUMBLE_R' ... "
        echo "$ORIG_RUMBLE_R" | tee "${GAMEPAD_DEV}rumble_intensity_right" > /dev/null 2>&1 || true
        sleep 0.5
        echo "done"
    fi

    if [[ -n "$ORIG_EFFECT" ]] && [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}effect" ]]; then
        echo -n "  effect -> '$ORIG_EFFECT' ... "
        echo "$ORIG_EFFECT" | tee "${LED_DEV}effect" > /dev/null 2>&1 || true
        sleep 0.5
        echo "done"
    fi

    if [[ -n "$ORIG_ENABLED" ]] && [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}enabled" ]]; then
        echo -n "  enabled -> '$ORIG_ENABLED' ... "
        echo "$ORIG_ENABLED" | tee "${LED_DEV}enabled" > /dev/null 2>&1 || true
        sleep 0.5
        echo "done"
    fi

    if [[ -n "$ORIG_SPEED" ]] && [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}speed" ]]; then
        echo -n "  speed -> '$ORIG_SPEED' ... "
        echo "$ORIG_SPEED" | tee "${LED_DEV}speed" > /dev/null 2>&1 || true
        sleep 0.5
        echo "done"
    fi

    if [[ -n "$ORIG_BRIGHTNESS" ]] && [[ -n "$LED_DEV" ]] && [[ -e "${LED_DEV}brightness" ]]; then
        echo -n "  brightness -> '$ORIG_BRIGHTNESS' ... "
        echo "$ORIG_BRIGHTNESS" | tee "${LED_DEV}brightness" > /dev/null 2>&1 || true
        sleep 0.5
        echo "done"
    fi

}

# ══════════════════════════════════════════════════════════════════════════════
# Suspend/resume test: an RGB change must survive the transition.
# After resume cfg_setup_fn re-reads the profile from the MCU, so the readback
# below reflects the device rather than the driver cache.
# ══════════════════════════════════════════════════════════════════════════════
test_suspend() {
    local MARK WANT GOT
    local succ_before succ_after fail_before fail_after
    local out rc elapsed t0

    if [[ -z "$LED_DEV" ]] || [[ ! -e "${LED_DEV}effect" ]]; then
        skip "suspend — LED device not present"
        return
    fi

    if [[ ! -e /sys/power/state ]] || ! grep -qw "$SUSPEND_MODE" /sys/power/state; then
        skip "suspend — '$SUSPEND_MODE' is not offered by /sys/power/state ($(tr '\n' ' ' < /sys/power/state 2>/dev/null))"
        return
    fi

    if ! command -v rtcwake > /dev/null 2>&1 && [[ ! -w /sys/class/rtc/rtc0/wakealarm ]]; then
        skip "suspend — no wake source: rtcwake missing and RTC wakealarm not writable"
        return
    fi

    echo "  state '$SUSPEND_MODE' for ${SUSPEND_SECS}s; mem_sleep: $(tr '\n' ' ' < /sys/power/mem_sleep 2>/dev/null)"

    MARK=$(mark)
    WANT="breathe"

    if ! echo "$WANT" | tee "${LED_DEV}effect" > /dev/null 2>&1; then
        fail "could not set effect='$WANT' before suspend"
        return
    fi
    sleep 1

    succ_before=$(pm_stat success)
    fail_before=$(pm_stat fail)
    t0=$(date +%s)

    if command -v rtcwake > /dev/null 2>&1; then
        out=$(rtcwake --mode "$SUSPEND_MODE" --seconds "$SUSPEND_SECS" 2>&1)
        rc=$?
        if (( rc != 0 )); then
            note "rtcwake failed (rc=$rc): ${out:-no output}; retrying with a hand-armed RTC alarm"
            out=$(suspend_via_systemd "$SUSPEND_SECS")
            rc=$?
        fi
    else
        out=$(suspend_via_systemd "$SUSPEND_SECS")
        rc=$?
    fi

    elapsed=$(( $(date +%s) - t0 ))
    succ_after=$(pm_stat success)
    fail_after=$(pm_stat fail)

    echo "  suspend command returned $rc after ${elapsed}s (asked for ${SUSPEND_SECS}s)"
    echo "  suspend_stats: success ${succ_before:-?} -> ${succ_after:-?}, fail ${fail_before:-?} -> ${fail_after:-?}"
    [[ -n "$out" ]] && echo "  command output: $out"

    if (( rc != 0 )); then
        fail "suspend command failed (rc=$rc)"
        report_pm_state
        check_pm_dmesg "$MARK"
        return
    fi

    # Without this check the RGB read-back below would pass vacuously: LED
    # state survives trivially if the machine was never put to sleep.
    if [[ -z "$succ_after" && -z "$fail_after" ]]; then
        note "no counters under /sys/power/suspend_stats: cannot prove the kernel slept"
    elif [[ "$succ_after" == "$succ_before" && "$fail_after" == "$fail_before" ]]; then
        fail "kernel never attempted a sleep state: suspend_stats did not move"
        report_pm_state
        check_pm_dmesg "$MARK"
        return
    elif [[ "$fail_after" != "$fail_before" ]]; then
        fail "kernel tried to suspend and failed: last_failed_step=$(pm_stat last_failed_step) errno=$(pm_stat last_failed_errno) dev=$(pm_stat last_failed_dev)"
        report_pm_state
        check_pm_dmesg "$MARK"
        return
    else
        pass "kernel entered and left a sleep state (success ${succ_before:-?} -> ${succ_after:-?})"
        if (( elapsed < SUSPEND_SECS / 2 )); then
            note "returned after ${elapsed}s, well before the ${SUSPEND_SECS}s alarm: something woke the machine early"
            list_wakeup_sources
        fi
    fi

    # Give the driver time to re-bind, re-read the mode and the RGB profile.
    sleep 8
    if ! refresh_devs 15; then
        fail "sysfs lost after resume"
        return
    fi

    GOT=$(cat "${LED_DEV}effect" 2>/dev/null | tr -d '\n')
    if [[ "$GOT" == "$WANT" ]]; then
        pass "RGB state present on the MCU after resume ('$GOT')"
    else
        fail "RGB state after resume: expected '$WANT', got '$GOT'"
    fi

    # A store issued after resume must be accepted: the command gate has to be
    # open again by the time the MCU is usable.
    check_attr "${LED_DEV}effect" "chroma" "chroma" 0.5
    sleep 0.5
    check_attr "${LED_DEV}effect" "$GOT" "$GOT" 0.5

    check_dmesg_since "$MARK" "suspend/resume"
    check_pm_dmesg "$MARK"
}

echo "=== MSI Claw HID Driver Attribute Test ==="
echo

LED_DEV=$(find_led_dev 2>/dev/null || true)
GAMEPAD_DEV=$(find_gamepad_dev || true)

if [[ -z "$GAMEPAD_DEV" ]]; then
    echo -e "${RED}ERROR${NC}: No MSI Claw gamepad sysfs node found. Is the driver loaded and device connected?"
    exit 1
fi

# ── Save current state once; restore_state() runs after the last pass ───────
ORIG_MODE=$(cat "${GAMEPAD_DEV}gamepad_mode"    2>/dev/null || echo "xinput")
ORIG_MKEYS=$(cat "${GAMEPAD_DEV}mkeys_function" 2>/dev/null || echo "macro")
ORIG_M1=$([[ -e "${GAMEPAD_DEV}button_m1" ]] && cat "${GAMEPAD_DEV}button_m1" 2>/dev/null || echo "")
ORIG_M2=$([[ -e "${GAMEPAD_DEV}button_m2" ]] && cat "${GAMEPAD_DEV}button_m2" 2>/dev/null || echo "")
ORIG_RUMBLE_L=$(cat "${GAMEPAD_DEV}rumble_intensity_left"  2>/dev/null || echo "")
ORIG_RUMBLE_R=$(cat "${GAMEPAD_DEV}rumble_intensity_right" 2>/dev/null || echo "")
ORIG_EFFECT=$(cat "${LED_DEV}effect"      2>/dev/null || echo "")
ORIG_ENABLED=$(cat "${LED_DEV}enabled"    2>/dev/null || echo "")
ORIG_SPEED=$(cat "${LED_DEV}speed"        2>/dev/null || echo "")
ORIG_BRIGHTNESS=$(cat "${LED_DEV}brightness" 2>/dev/null || echo "")

echo "--- Saved: gamepad_mode='$ORIG_MODE' mkeys_function='$ORIG_MKEYS'"
echo "--- Saved: button_m1='$ORIG_M1' button_m2='$ORIG_M2'"
echo "--- Saved: rumble_left='$ORIG_RUMBLE_L' rumble_right='$ORIG_RUMBLE_R'"
echo "--- Saved: effect='$ORIG_EFFECT' enabled='$ORIG_ENABLED' speed='$ORIG_SPEED' brightness='$ORIG_BRIGHTNESS'"

echo "Gamepad sysfs: $GAMEPAD_DEV"
[[ -n "$LED_DEV" ]] && echo "LED sysfs:     $LED_DEV" \
                     || echo -e "${YELLOW}WARN${NC}: LED device not found, RGB tests will be skipped."
echo "Modes to test: $MODES"
echo "Start-of-run gamepad_mode: $ORIG_MODE"
[[ $RUN_SUSPEND -eq 1 ]] && note "--suspend: the machine will suspend and needs to wake" \
                         || note "suspend test skipped (use --suspend)"
[[ $RUN_RACE -eq 1 ]]    && note "--race: concurrent RGB stores enabled" \
                         || note "race test skipped (use --race)"
echo

for mode in $MODES; do
    echo "################ SUITE PASS: gamepad_mode = $mode ################"
    if ! refresh_devs 8; then
        echo -e "${RED}ERROR${NC}: sysfs unavailable, cannot start the '$mode' pass"
        FAIL=$((FAIL + 1))
        break
    fi
    switch_to_mode "$mode" || { FAIL=$((FAIL + 1)); continue; }
    echo "Gamepad sysfs: $GAMEPAD_DEV"
    echo
    run_suite "$mode"
    echo
    echo "--- End of $mode pass: PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
    echo
done

# ══════════════════════════════════════════════════════════════════════════════
if (( RUN_SUSPEND )); then
    echo "=== Suspend / resume ==="
    test_suspend
    echo
fi

# Single restore point: every pass has run and the suspend test is done.
restore_state
echo

# ── modprobe reload ──────────────────────────────────────────────────────────
echo "=== modprobe unload/reload ==="
if ! modinfo hid_msi > /dev/null 2>&1; then
    skip "hid_msi module not found (built-in?), skipping modprobe test"
else
    UNLOAD_TIME=$(mark)
    echo -n "  modprobe -r hid_msi ... "
    if modprobe -r hid_msi 2>/dev/null; then
        echo "done"
    else
        fail "modprobe -r hid_msi failed"
    fi
    sleep 1
    check_dmesg_since "$UNLOAD_TIME" "modprobe -r"

    LOAD_TIME=$(mark)
    echo -n "  modprobe hid_msi ... "
    if modprobe hid_msi 2>/dev/null; then
        echo "done"
    else
        fail "modprobe hid_msi failed"
    fi
    sleep 2
    refresh_devs 10 || true
    check_dmesg_since "$LOAD_TIME" "modprobe load"
fi
echo

# ══════════════════════════════════════════════════════════════════════════════
echo "=== Results ==="
echo -e "  ${GREEN}PASS${NC}: $PASS"
echo -e "  ${RED}FAIL${NC}: $FAIL"
echo -e "  ${YELLOW}SKIP${NC}: $SKIP"
echo

if [[ $FAIL -gt 0 ]]; then
    echo -e "${RED}TEST SUITE FAILED${NC}"
    exit 1
else
    echo -e "${GREEN}TEST SUITE PASSED${NC}"
    exit 0
fi
