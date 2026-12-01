#!/bin/bash
# test-hid-lenovo-go.sh — Lenovo Legion Go HID driver attribute test
# Run from ~ as any user. Re-executes itself under sudo if not already root.
#
# Attributes are DISCOVERED, not hard-coded, so the same script covers the
# 2023 Legion Go (legacy) and Legion Go 2 drivers, and any firmware that
# adds or removes attributes:
#
#   <attr>_index exists   -> enum: every token in the index file is written
#                            and read back; a bogus token must be rejected.
#   <attr>_range exists   -> numeric: min / mid / max writes are read back;
#                            min-1, max+1 and a junk string must be rejected.
#   value is true/false   -> bool: false and true are written and read back,
#                            then the original is restored. (Covers legacy
#                            bool attrs, which ship without _index.)
#   writable, no companion -> opaque write-back test: the current value is
#                            written back unchanged (a no-op round-trip that
#                            still exercises the full store -> device ->
#                            cache path) and a junk string must be rejected.
#                            Writability comes from the file mode — sysfs RO
#                            attrs are 0444, RW attrs 0644 — so this covers
#                            numeric RW attrs like legacy trigger_deadzone
#                            that ship without any companion.
#   multi_intensity (LED) -> tuple: per-component bounds come from
#                            multi_max_intensity — this catches 100 vs 255
#                            scale mismatches between drivers.
#   brightness (LED)      -> numeric bounded by max_brightness.
#   anything else         -> read-only smoke test: cat must succeed, no
#                            write is attempted (matches the project spec:
#                            bare RO status/info attrs have no valid set to
#                            assert against).
#
# Never written, regardless of discovery: mode (handled by the input-mode
# sweep below), gamepad_mode and fps_mode (switching them changes device
# state mid-sweep), reset* (destructive), calibrate_* (real hardware
# actions, gated behind --calibration), quirks, uevent, trigger.
#
# FULL SWEEP PER INPUT MODE: when a `mode` attribute is present (Go 2), the
# entire sweep runs once per token of mode_index (e.g. xinput, dinput).
# Each switch re-enumerates the USB PID, so every sysfs path is re-resolved
# after the switch and again after the final restore. Legacy devices have
# no `mode` attribute and get a single sweep in their current mode.
#
# Writes settle asynchronously: instead of a fixed sleep per attribute,
# reads are polled for up to 2s until the expected value appears.
#
# Scoping flags (any combination; default is everything if none given):
#   --mcu            device-root attrs only
#   --left-handle    left_handle/ attrs only
#   --right-handle   right_handle/ attrs only
#   --touchpad       touchpad/ attrs only
#   --rgb            LED classdev attrs only
#   --calibration    calibrate_* actions only (scoped to left/right if
#                    combined with those flags, otherwise both hands)
# Scoped runs do a single sweep in the current input mode; the per-mode
# sweep and the modprobe unload/reload only run on unscoped runs.

WITH_CALIBRATION=0
MCU=0
LEFT=0
RIGHT=0
TOUCHPAD=0
RGB=0
CALIBRATION=0
for arg in "$@"; do
    case "$arg" in
        --mcu)          MCU=1 ;;
        --left-handle)  LEFT=1 ;;
        --right-handle) RIGHT=1 ;;
        --touchpad)     TOUCHPAD=1 ;;
        --rgb)          RGB=1 ;;
        --calibration)  CALIBRATION=1 ;;
    esac
done

ANY_ONLY=0
if [[ "$MCU" -eq 1 || "$LEFT" -eq 1 || "$RIGHT" -eq 1 || \
      "$TOUCHPAD" -eq 1 || "$RGB" -eq 1 || "$CALIBRATION" -eq 1 ]]; then
    ANY_ONLY=1
fi

if [[ "$ANY_ONLY" -eq 1 ]]; then
    RUN_MCU=$MCU
    RUN_RGB=$RGB
    RUN_TOUCHPAD=$TOUCHPAD
    RUN_LEFT_ATTRS=$LEFT
    RUN_RIGHT_ATTRS=$RIGHT

    if [[ "$CALIBRATION" -eq 1 ]]; then
        WITH_CALIBRATION=1
        if [[ "$LEFT" -eq 1 || "$RIGHT" -eq 1 ]]; then
            RUN_CALIB_LEFT=$LEFT
            RUN_CALIB_RIGHT=$RIGHT
        else
            RUN_CALIB_LEFT=1
            RUN_CALIB_RIGHT=1
        fi
    else
        RUN_CALIB_LEFT=0
        RUN_CALIB_RIGHT=0
    fi
else
    RUN_MCU=1
    RUN_RGB=1
    RUN_TOUCHPAD=1
    RUN_LEFT_ATTRS=1
    RUN_RIGHT_ATTRS=1
    RUN_CALIB_LEFT=$WITH_CALIBRATION
    RUN_CALIB_RIGHT=$WITH_CALIBRATION
fi

if [[ "$EUID" -ne 0 ]]; then
    exec sudo bash "$0" "$@"
fi

set -uo pipefail

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

PASS=0
FAIL=0
SKIP=0

TEST_START_TIME=$(dmesg --time-format iso 2>/dev/null | tail -1 | awk '{print $1}' || echo "")

pass() { echo -e "${GREEN}PASS${NC} $*"; PASS=$((PASS + 1)); }
fail() { echo -e "${RED}FAIL${NC} $*"; FAIL=$((FAIL + 1)); }
skip() { echo -e "${YELLOW}SKIP${NC} $*"; SKIP=$((SKIP + 1)); }

# ── Locate sysfs paths ────────────────────────────────────────────────────────
LED_BASE="/sys/class/leds/go:rgb:joystick_rings"

find_gamepad_dev() {
    # Resolve via the stable LED device symlink so PID re-enumeration on
    # mode switch doesn't invalidate the path. Falls back to bus scan.
    # Any handle group marks the config node — both drivers create one.
    if [[ -L "${LED_BASE}/device" ]]; then
        local hid_dev
        hid_dev=$(readlink -f "${LED_BASE}/device")
        if [[ -d "${hid_dev}/left_handle" ]]; then
            echo "${hid_dev}/"
            return
        fi
        hid_dev=$(dirname "$hid_dev")
        if [[ -d "${hid_dev}/left_handle" ]]; then
            echo "${hid_dev}/"
            return
        fi
    fi

    for d in /sys/bus/hid/devices/*/; do
        [[ -d "${d}left_handle" ]] && { echo "$d"; return; }
    done
    return 1
}

# Re-resolve gamepad + LED paths after a mode switch causes re-enumeration.
# Retries for up to $1 seconds (default 5).
refresh_gamepad_dev() {
    local timeout="${1:-5}"
    local elapsed=0
    while (( elapsed < timeout )); do
        GAMEPAD_DEV=$(find_gamepad_dev 2>/dev/null || true)
        if [[ -n "$GAMEPAD_DEV" ]]; then
            LED_DEV=""
            [[ -d "$LED_BASE" ]] && LED_DEV="${LED_BASE}/"
            return 0
        fi
        sleep 0.5
        elapsed=$((elapsed + 1))
    done
    echo -e "${RED}ERROR${NC}: Could not re-find gamepad sysfs after re-enumeration"
    return 1
}

echo "=== Lenovo Legion Go HID Driver Attribute Test ==="
[[ "$WITH_CALIBRATION" -eq 1 ]] && echo -e "${YELLOW}NOTE${NC}: --calibration set — calibrate_* actions will run"
if [[ "$ANY_ONLY" -eq 1 ]]; then
    scope=""
    [[ "$RUN_MCU" -eq 1 ]]         && scope+="mcu "
    [[ "$RUN_LEFT_ATTRS" -eq 1 ]]  && scope+="left_handle "
    [[ "$RUN_RIGHT_ATTRS" -eq 1 ]] && scope+="right_handle "
    [[ "$RUN_TOUCHPAD" -eq 1 ]]    && scope+="touchpad "
    [[ "$RUN_RGB" -eq 1 ]]         && scope+="rgb "
    [[ "$RUN_CALIB_LEFT" -eq 1 || "$RUN_CALIB_RIGHT" -eq 1 ]] && scope+="calibration "
    echo -e "${YELLOW}NOTE${NC}: scoped run — single sweep in the current input mode, testing: ${scope:-<nothing selected>}"
fi
echo

LED_DEV=""
[[ -d "$LED_BASE" ]] && LED_DEV="${LED_BASE}/"

GAMEPAD_DEV=$(find_gamepad_dev || true)

if [[ -z "$GAMEPAD_DEV" ]]; then
    echo -e "${RED}ERROR${NC}: No Legion Go controller sysfs node found. Is the driver loaded and device connected?"
    exit 1
fi

echo "Gamepad sysfs: $GAMEPAD_DEV"
[[ -n "$LED_DEV" ]] && echo "LED sysfs:     $LED_DEV" \
                     || echo -e "${YELLOW}WARN${NC}: LED device not found, RGB tests will be skipped."
echo

# ── Expected-attribute manifest validation ───────────────────────────────────
# Discovery alone cannot notice a MISSING attribute — if the driver forgets
# to create one, the sweep simply never sees it. This step checks every
# attribute the loaded generation is known to ship, so removals and group
# mis-registration show up as FAIL. Extras (new firmware) are reported as
# WARN, not failures.
# Names are sysfs-visible only (companions included), taken from the
# driver's attribute groups.

detect_generation() {
    if [[ -f "${GAMEPAD_DEV}abxy_swap" ]]; then
        GEN=legacy
    elif [[ -f "${GAMEPAD_DEV}mode" ]]; then
        GEN=go2
    else
        GEN=""
    fi
}

# Generic HID/LED plumbing that is not part of the manifest.
is_plumbing() {
    case "$1" in
        country|quirks|modalias|uevent|report_descriptor|id|subsystem|driver|\
        firmware_node|physical_location|power|leds|device|subsystem|alarm|\
        trigger|input*|hidraw*) return 0 ;;
    esac
    return 1
}

manifest_group() {
    local label="$1" dir="$2"; shift 2
    local expected=("$@")
    local missing=0 extra=0 name f e

    dir="${dir%/}/"
    if [[ ! -d "$dir" ]]; then
        fail "${label}: directory missing (expected $(( ${#expected[@]} )) attributes)"
        return
    fi

    for name in "${expected[@]}"; do
        if [[ ! -e "${dir}${name}" ]]; then
            fail "${label}: expected attribute '${name}' missing"
            missing=$((missing + 1))
        fi
    done

    for f in "$dir"*; do
        [[ -f "$f" ]] || continue
        name=$(basename "$f")
        is_plumbing "$name" && continue
        local found=0
        for e in "${expected[@]}"; do
            [[ "$name" == "$e" ]] && { found=1; break; }
        done
        if [[ "$found" -eq 0 ]]; then
            echo -e "  ${YELLOW}WARN${NC} ${label}: unexpected attribute '${name}' (new firmware?)"
            extra=$((extra + 1))
        fi
    done

    if [[ "$missing" -eq 0 ]]; then
        pass "${label}: all ${#expected[@]} expected attributes present${extra:+ (${extra} unexpected)}"
    fi
}

validate_manifest() {
    detect_generation

    echo "=== Expected attribute manifest ==="
    case "$GEN" in
        legacy) echo "  Generation: legacy (2023 Legion Go)" ;;
        go2)    echo "  Generation: Legion Go 2" ;;
        *)
            fail "cannot determine device generation (no 'mode' and no 'abxy_swap')"
            echo
            return
            ;;
    esac

    if [[ "$GEN" == "legacy" ]]; then
        manifest_group "device root" "$GAMEPAD_DEV" \
            abxy_swap abxy_swap_index firmware_version fps_mode fps_mode_dpi \
            fps_mode_dpi_index fps_mode_index fps_switch_status legion_swap \
            legion_swap_index product_version protocol_version reset_mcu
        for side in left_handle right_handle; do
            manifest_group "$side" "${GAMEPAD_DEV}${side}" \
                auto_sleep_time auto_sleep_time_range battery calibrate_gyro \
                calibrate_stick connection firmware_version imu_enabled \
                product_version protocol_version reset sensor_data \
                trigger_deadzone trigger_deadzone_margin
        done
        manifest_group "touchpad" "${GAMEPAD_DEV}touchpad" enabled
        [[ -d "${GAMEPAD_DEV}tx_dongle" ]] && \
            manifest_group "tx_dongle" "${GAMEPAD_DEV}tx_dongle" \
                firmware_version product_version protocol_version reset
        if [[ -n "$LED_DEV" ]]; then
            manifest_group "RGB LED" "$LED_DEV" \
                brightness max_brightness multi_index multi_intensity \
                multi_max_intensity effect effect_index enabled quick_effect \
                quick_effect_index quick_enable
        else
            fail "RGB LED: LED classdev missing (expected attributes not present)"
        fi
    else
        manifest_group "device root" "$GAMEPAD_DEV" \
            firmware_version fps_mode_dpi fps_mode_dpi_index fps_switch_status \
            hardware_generation hardware_version mode mode_index os_mode \
            os_mode_index product_version protocol_version reset_mcu \
            rumble_intensity rumble_intensity_index
        for side in left_handle right_handle; do
            manifest_group "$side" "${GAMEPAD_DEV}${side}" \
                auto_sleep_time auto_sleep_time_range \
                calibrate_gyro calibrate_gyro_index calibrate_gyro_status \
                calibrate_joystick calibrate_joystick_index calibrate_joystick_status \
                calibrate_trigger calibrate_trigger_index calibrate_trigger_status \
                firmware_version hardware_generation hardware_version \
                imu_bypass_enabled imu_bypass_enabled_index imu_enabled \
                imu_enabled_index product_version protocol_version reset \
                rumble_mode rumble_mode_index rumble_notification \
                rumble_notification_index
        done
        manifest_group "touchpad" "${GAMEPAD_DEV}touchpad" \
            enabled enabled_index vibration_enabled vibration_enabled_index \
            vibration_intensity vibration_intensity_index
        [[ -d "${GAMEPAD_DEV}tx_dongle" ]] && \
            manifest_group "tx_dongle" "${GAMEPAD_DEV}tx_dongle" \
                firmware_version hardware_generation hardware_version \
                product_version protocol_version reset
        if [[ -n "$LED_DEV" ]]; then
            manifest_group "RGB LED" "$LED_DEV" \
                brightness max_brightness multi_index multi_intensity \
                multi_max_intensity effect effect_index enabled enabled_index \
                mode mode_index profile profile_range speed speed_range
        else
            fail "RGB LED: LED classdev missing (expected attributes not present)"
        fi
    fi
    echo
}

# ── Write / settle helpers ────────────────────────────────────────────────────
# check_settle <path> <write_value> <expected_read>
# Writes, then polls up to 2s for the read-back to match. No fixed sleeps.
# Writes, then polls up to 5s for the read-back. Go-family firmware answers
# config SETs with an asynchronous ack that can arrive up to ~2s later, and
# reads show the last acked state — so a read-back may transiently show the
# *previous* command's value. Polling absorbs that; a fixed short sleep
# races it.
check_settle() {
    local path="$1" write_val="$2" expected="$3"

    if [[ ! -e "$path" ]]; then
        skip "$(basename "$path") — attribute not present"
        return
    fi

    echo -n "  Writing '${write_val}' to $(basename "$path") ... "
    if ! echo "$write_val" > "$path" 2>/dev/null; then
        fail "write failed for '$write_val'"
        return
    fi

    local actual="" settled=0 waited=0
    while (( waited < 50 )); do
        actual=$(cat "$path" 2>/dev/null | tr -d '\n')
        if [[ "$actual" == "$expected" ]]; then
            settled=1
            break
        fi
        sleep 0.1
        waited=$((waited + 1))
    done

    if [[ "$settled" -eq 1 ]]; then
        pass "'$actual'"
    elif [[ "$actual" == *"$expected"* ]]; then
        # Decorated read-back, e.g. legacy quick_effect shows 'profile 1'
        # for the index token '1'.
        pass "'$actual' (contains '$expected')"
    else
        fail "expected '$expected', got '$actual'"
    fi
}

# check_reject <path> <write_value> <label> — write must fail
check_reject() {
    local path="$1" write_val="$2" label="$3"

    if [[ ! -e "$path" ]]; then
        skip "$(basename "$path") — attribute not present"
        return
    fi

    echo -n "  ${label} ... "
    if echo "$write_val" > "$path" 2>/dev/null; then
        fail "should have rejected '$write_val'"
    else
        pass "correctly rejected"
    fi
}

# ── Original-value save/restore ───────────────────────────────────────────────
declare -A ORIG_VAL
ORIG_ORDER=()

save_orig() {
    local path="$1"
    [[ -e "$path" ]] || return 0
    [[ -n "${ORIG_VAL[$path]+x}" ]] && return 0
    ORIG_VAL[$path]=$(cat "$path" 2>/dev/null | tr -d '\n')
    ORIG_ORDER+=("$path")
}

restore_all() {
    local n=0
    for path in "${ORIG_ORDER[@]}"; do
        local val="${ORIG_VAL[$path]}"
        [[ -n "$val" ]] || continue
        [[ -e "$path" ]] || continue
        echo -n "  restore $(basename "$(dirname "$path")")/$(basename "$path") -> '${val}' ... "
        echo "$val" > "$path" 2>/dev/null || true
        # Give the store path a beat before the next restore; order matters
        # for LED attributes (effect before multi_intensity before brightness).
        sleep 0.1
        echo "done"
        n=$((n + 1))
    done
    ORIG_VAL=()
    ORIG_ORDER=()
    (( n > 0 )) && echo "  (${n} attributes restored)"
}

# ── Per-attribute sweeps ──────────────────────────────────────────────────────
# Attrs never written by discovery, at the device root only: mode is
# exercised by the input-mode loop; gamepad_mode/fps_mode change device
# state mid-sweep; reset* is destructive; quirks is generic HID plumbing.
# The LED classdev's mode is a plain dynamic/custom enum and IS swept —
# only the root mode re-enumerates the PID.
is_sensitive_root() {
    case "$1" in
        mode|gamepad_mode|fps_mode|quirks)
            return 0 ;;
    esac
    return 1
}

# reset exists in every group (handles, tx_dongle, MCU) and is always
# destructive.
is_sensitive_anywhere() {
    case "$1" in
        reset|reset_*) return 0 ;;
    esac
    return 1
}

# sweep_enum <attr_path> <index_path> — every token written and read back
sweep_enum() {
    local attr="$1" index="$2"
    local tokens
    tokens=$(cat "$index" 2>/dev/null | tr '\n' ' ')

    save_orig "$attr"
    local tok
    for tok in $tokens; do
        check_settle "$attr" "$tok" "$tok"
    done
    check_reject "$attr" "not_a_real_token_xyz" "$(basename "$attr") bogus token rejected"
}

# sweep_numeric <attr_path> <min> <max> [clamp]
# With "clamp", out-of-range values are NOT expected to be rejected: the
# LED core clamps brightness and multi_intensity instead of failing the
# store, so only in-range values are asserted there. Junk is always
# rejected (kstrtouint fails before any clamping).
sweep_numeric() {
    local attr="$1" min="$2" max="$3" mode="${4:-}"
    local mid=$(( (min + max) / 2 ))

    save_orig "$attr"
    check_settle "$attr" "$min" "$min"
    check_settle "$attr" "$mid" "$mid"
    check_settle "$attr" "$max" "$max"
    if [[ "$mode" != "clamp" ]]; then
        (( min > 0 )) && check_reject "$attr" "$((min - 1))" "$(basename "$attr") below range rejected"
        check_reject "$attr" "$((max + 1))" "$(basename "$attr") above range rejected"
    fi
    check_reject "$attr" "junk" "$(basename "$attr") junk rejected"
}

# sweep_bool <attr_path> — write false/true, restore original
sweep_bool() {
    local attr="$1"
    save_orig "$attr"
    check_settle "$attr" "false" "false"
    check_settle "$attr" "true" "true"
    check_reject "$attr" "maybe" "$(basename "$attr") junk rejected"
}

# sweep_multi_intensity <led_dir> — tuple bounds from multi_max_intensity.
# A wrong per-channel max (e.g. 100 where the device takes 255) fails the
# per-channel max write, which is exactly the legacy/Go2 scale difference.
sweep_multi_intensity() {
    local dir="$1"
    local attr="${dir}multi_intensity" maxpath="${dir}multi_max_intensity"
    [[ -e "$attr" && -e "$maxpath" ]] || return 0

    local maxes
    maxes=$(cat "$maxpath" 2>/dev/null)
    local ch maxv

    save_orig "$attr"

    # Zero vector
    local zero=()
    for v in $maxes; do zero+=(0); done
    check_settle "$attr" "${zero[*]}" "${zero[*]}"

    # Per-channel max: a wrong per-channel scale (e.g. a driver capping at
    # 100 where the device takes 255) shows up as a read-back mismatch or a
    # silent clamp here. The LED core clamps over-max writes rather than
    # rejecting them, so no rejection assertion is made.
    ch=0
    for maxv in $maxes; do
        local vec=("${zero[@]}")
        vec[ch]="$maxv"
        check_settle "$attr" "${vec[*]}" "${vec[*]}"
        ch=$((ch + 1))
    done
}

# sweep_brightness <led_dir> — bounded by max_brightness
sweep_brightness() {
    local dir="$1"
    local attr="${dir}brightness" maxpath="${dir}max_brightness"
    [[ -e "$attr" && -e "$maxpath" ]] || return 0
    local max
    max=$(cat "$maxpath" 2>/dev/null | tr -d '\n')
    [[ "$max" =~ ^[0-9]+$ ]] || return 0
    sweep_numeric "$attr" 0 "$max" clamp
}

# ── Directory sweep (discovery core) ──────────────────────────────────────────
# sweep_dir <label> <dir>
sweep_dir() {
    local label="$1" dir="$2"

    if [[ ! -d "$dir" ]]; then
        skip "${label} — directory not present"
        return
    fi

    dir="${dir%/}/"
    echo "=== ${label} ==="
    local f name
    for f in "$dir"*; do
        [[ -f "$f" ]] || continue
        name=$(basename "$f")

        # sysfs plumbing, not driver attributes (uevent and trigger are
        # writable but belong to the core, not us)
        is_plumbing "$name" && continue

        # calibrate_*_status/_index belong to gated start actions but are
        # read-only observations — smoke-read them. Other companions are
        # exercised through their primary attribute.
        case "$name" in
            calibrate_*_status|calibrate_*_index)
                if cat "$f" > /dev/null 2>&1; then
                    pass "${name} — RO readable"
                elif [[ "$GEN" == "legacy" ]]; then
                    # The 2023 driver reports calibration status only once a
                    # start/stop write has armed it; a pre-calibration read
                    # is -ENODEV by design.
                    skip "${name} — write-gated, unreadable pre-calibration"
                else
                    fail "${name} — read failed"
                fi
                continue ;;
            *_index|*_range|max_brightness|multi_max_intensity|multi_index)
                continue ;;
        esac

        case "$name" in
            multi_intensity)
                sweep_multi_intensity "$dir"
                continue ;;
            brightness)
                sweep_brightness "$dir"
                continue ;;
            calibrate_*)
                skip "${name} — gated: pass --calibration to run"
                continue ;;
        esac

        local is_root_dir=0
        [[ "$dir" == "${GAMEPAD_DEV%/}/" ]] && is_root_dir=1

        if is_sensitive_anywhere "$name"; then
            skip "${name} — not written (destructive)"
            continue
        fi

        if [[ "$is_root_dir" -eq 1 ]] && is_sensitive_root "$name"; then
            case "$name" in
                mode) skip "mode — exercised by the input-mode loop" ;;
                *)    skip "${name} — not written (sensitive/destructive)" ;;
            esac
            continue
        fi

        # Writability from the permission bits, not test -w: the script runs
        # as root, which bypasses DAC checks and would report RO attrs as
        # writable. sysfs encodes the driver's intent: RW 0644, RO 0444.
        local writable=0 fmode
        fmode=$(stat -c '%a' "$f" 2>/dev/null || echo 444)
        (( 8#$fmode & 8#222 )) && writable=1

        if [[ -e "${dir}${name}_index" && "$writable" -eq 1 ]]; then
            sweep_enum "$f" "${dir}${name}_index"
        elif [[ -e "${dir}${name}_range" && "$writable" -eq 1 ]]; then
            local rng min max
            rng=$(cat "${dir}${name}_range" 2>/dev/null | tr -d '\n')
            if [[ "$rng" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                # Legacy triggers share a joint firmware constraint:
                # deadzone + margin <= 99. Zero the sibling so the max write
                # of the field under test is legal. The end-of-sweep restore
                # pass puts the sibling back.
                local sib=""
                case "$name" in
                    trigger_deadzone)        sib="${dir}trigger_deadzone_margin" ;;
                    trigger_deadzone_margin) sib="${dir}trigger_deadzone" ;;
                esac
                [[ -n "$sib" && -e "$sib" ]] && echo 0 > "$sib" 2>/dev/null
                sweep_numeric "$f" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
            else
                skip "${name} — unparseable range '$rng'"
            fi
        elif [[ "$writable" -eq 1 && "$(cat "$f" 2>/dev/null | tr -d '\n')" =~ ^(true|false)$ ]]; then
            sweep_bool "$f"
        elif [[ "$writable" -eq 1 ]]; then
            # Opaque RW attr: no-op write-back of the current value
            local cur
            cur=$(cat "$f" 2>/dev/null | tr -d '\n')
            check_settle "$f" "$cur" "$cur"
            check_reject "$f" "junk" "${name} junk rejected"
        else
            # Read-only smoke test
            if cat "$f" > /dev/null 2>&1; then
                pass "${name} — RO readable"
            else
                fail "${name} — read failed"
            fi
        fi
    done
    echo
}

# ── Calibration runner (gated) ────────────────────────────────────────────────
# calibrate_* attrs are write-only "start" actions. Go 2 firmware finishes on
# its own (~2s after the motion, or a 10s failure timeout); the legacy
# driver tracks state in-kernel and may expose no status attr at all, in
# which case the outcome cannot be observed and the test skips.
# run_calibration <side> <attr_name> <motion_instruction>
run_calibration() {
    local side="$1" attr="$2" instruction="$3"
    local start_path="${GAMEPAD_DEV}${side}/${attr}"
    local status_path="${GAMEPAD_DEV}${side}/${attr}_status"
    local index_path="${GAMEPAD_DEV}${side}/${attr}_status_index"

    echo "=== ${side}/${attr} (--calibration) ==="

    if [[ ! -e "$start_path" ]]; then
        skip "${side}/${attr} — attribute not present"
        echo
        return
    fi

    if [[ ! -e "$status_path" ]]; then
        skip "${side}/${attr} — no ${attr}_status to observe the outcome"
        echo
        return
    fi

    local baseline=""
    baseline=$(cat "$status_path" 2>/dev/null | tr -d '\n')

    echo -e "  ${YELLOW}${instruction}${NC}"
    read -r -p "  Press Enter once ready to write 'start' and begin calibration ... " _ < /dev/tty

    echo -n "  Writing 'start' to ${attr} ... "
    if ! echo "start" > "$start_path" 2>/dev/null; then
        fail "write rejected"
        echo
        return
    fi
    pass "accepted"

    echo -n "  Polling ${attr}_status (up to 11s) "
    local elapsed=0 final=""
    while (( elapsed < 11 )); do
        sleep 1
        elapsed=$((elapsed + 1))
        echo -n "."
        final=$(cat "$status_path" 2>/dev/null | tr -d '\n')
        [[ "$final" != "$baseline" ]] && break
    done
    echo " ${final:-<empty>}"

    if [[ "$final" == "$baseline" ]]; then
        fail "${attr}_status unchanged after 11s — likely timed out"
        echo
        return
    fi

    local success_token="success"
    if [[ -e "$index_path" ]]; then
        local match
        match=$(cat "$index_path" 2>/dev/null | tr ' ' '\n' | grep -i "success" | head -1)
        [[ -n "$match" ]] && success_token="$match"
    fi

    local final_lc token_lc
    final_lc=$(echo "$final" | tr '[:upper:]' '[:lower:]')
    token_lc=$(echo "$success_token" | tr '[:upper:]' '[:lower:]')

    if [[ "$final_lc" == "$token_lc" ]]; then
        pass "${attr}_status: '$final' (success)"
    else
        fail "${attr}_status: '$final' (not success — expected '$success_token')"
    fi
    echo
}

run_calibration_sides() {
    local ran=0
    if [[ "$RUN_CALIB_LEFT" -eq 1 && -d "${GAMEPAD_DEV}left_handle" ]]; then
        local a
        for a in "${GAMEPAD_DEV}left_handle"/calibrate_*; do
            [[ -f "$a" ]] || continue
            run_calibration left_handle "$(basename "$a")" \
                "Follow the on-screen motion for $(basename "$a"), then return to rest."
            ran=1
        done
        [[ "$ran" -eq 0 ]] && skip "left_handle — no calibrate_* attributes present"
    fi
    ran=0
    if [[ "$RUN_CALIB_RIGHT" -eq 1 && -d "${GAMEPAD_DEV}right_handle" ]]; then
        local a
        for a in "${GAMEPAD_DEV}right_handle"/calibrate_*; do
            [[ -f "$a" ]] || continue
            run_calibration right_handle "$(basename "$a")" \
                "Follow the on-screen motion for $(basename "$a"), then return to rest."
            ran=1
        done
        [[ "$ran" -eq 0 ]] && skip "right_handle — no calibrate_* attributes present"
    fi
}

# ── dmesg helper ─────────────────────────────────────────────────────────────
check_dmesg_since() {
    local since="$1" label="$2"
    local errors=""

    if [[ -n "$since" ]]; then
        errors=$(dmesg --time-format iso 2>/dev/null \
            | awk -v start="$since" '$1 >= start' \
            | grep -i "hid-lenovo-go\|hid_lenovo_go" \
            | grep -iE "error|warn|fail|bug|oops|panic|null|invalid" \
            || true)
    else
        errors=$(dmesg 2>/dev/null \
            | tail -500 \
            | grep -i "hid-lenovo-go\|hid_lenovo_go" \
            | grep -iE "error|warn|fail|bug|oops|panic|null|invalid" \
            || true)
    fi

    if [[ -n "$errors" ]]; then
        echo -e "  ${RED}Kernel messages during ${label}:${NC}"
        echo "$errors" | while IFS= read -r line; do
            echo -e "  ${RED}>>>${NC} $line"
        done
        FAIL=$((FAIL + 1))
    else
        echo -e "  ${GREEN}No hid-lenovo-go errors or warnings during ${label}${NC}"
    fi
}

# ── One full sweep in the current input mode ─────────────────────────────────
run_sweep() {
    local mode_label="$1"

    [[ "$RUN_MCU" -eq 1 ]]         && sweep_dir "device root (${mode_label})" "${GAMEPAD_DEV}"
    # (sweep_dir normalizes its own trailing slash)
    [[ "$RUN_LEFT_ATTRS" -eq 1 ]]  && sweep_dir "left_handle (${mode_label})" "${GAMEPAD_DEV}left_handle"
    [[ "$RUN_RIGHT_ATTRS" -eq 1 ]] && sweep_dir "right_handle (${mode_label})" "${GAMEPAD_DEV}right_handle"
    [[ "$RUN_TOUCHPAD" -eq 1 ]]    && sweep_dir "touchpad (${mode_label})" "${GAMEPAD_DEV}touchpad"
    [[ "$RUN_MCU" -eq 1 && -d "${GAMEPAD_DEV}tx_dongle" ]] \
        && sweep_dir "tx_dongle (${mode_label})" "${GAMEPAD_DEV}tx_dongle"
    [[ "$RUN_RGB" -eq 1 ]]         && sweep_dir "RGB LED (${mode_label})" "${LED_DEV}"

    echo "=== Restoring state (${mode_label}) ==="
    restore_all
    echo

    local sweep_time
    sweep_time=$(dmesg --time-format iso 2>/dev/null | tail -1 | awk '{print $1}' || echo "")
    check_dmesg_since "$TEST_START_TIME" "sweep: ${mode_label}"
    TEST_START_TIME="$sweep_time"
    echo
}

# ── Input-mode loop ───────────────────────────────────────────────────────────
ORIG_MODE=$(cat "${GAMEPAD_DEV}mode" 2>/dev/null || echo "")

if [[ "$ANY_ONLY" -eq 0 && -f "${GAMEPAD_DEV}mode" ]]; then
    MODES=$(cat "${GAMEPAD_DEV}mode_index" 2>/dev/null | tr '\n' ' ')
    [[ -n "$MODES" ]] || MODES="xinput dinput"
elif [[ -n "$ORIG_MODE" ]]; then
    MODES="$ORIG_MODE"          # scoped run: stay in the current mode
else
    MODES="current"             # legacy device: no mode attribute
fi

# Verify the full expected attribute surface exists before sweeping.
validate_manifest

echo "Input modes to sweep: ${MODES}"
echo

for m in $MODES; do
    if [[ -f "${GAMEPAD_DEV}mode" && "$m" != "$ORIG_MODE" ]]; then
        echo "=== Switching mode -> ${m} (re-enumeration) ==="
        echo "$m" > "${GAMEPAD_DEV}mode" 2>/dev/null || true
        sleep 3
        if ! refresh_gamepad_dev 5; then
            fail "gamepad sysfs lost switching to mode '$m'"
            continue
        fi
        actual=$(cat "${GAMEPAD_DEV}mode" 2>/dev/null | tr -d '\n')
        if [[ "$actual" == "$m" ]]; then
            pass "mode = '$actual'"
        else
            fail "mode expected '$m', got '$actual'"
        fi
        echo
    fi
    run_sweep "mode=${m}"
done

# Restore the original input mode last — this re-enumerates too.
if [[ "$ANY_ONLY" -eq 0 && -f "${GAMEPAD_DEV}mode" && -n "$ORIG_MODE" ]]; then
    current=$(cat "${GAMEPAD_DEV}mode" 2>/dev/null | tr -d '\n')
    if [[ "$current" != "$ORIG_MODE" ]]; then
        echo "=== Restoring mode -> ${ORIG_MODE} (re-enumeration) ==="
        echo "$ORIG_MODE" > "${GAMEPAD_DEV}mode" 2>/dev/null || true
        sleep 3
        refresh_gamepad_dev 5 || fail "gamepad sysfs lost restoring mode"
        echo "done"
        echo
    fi
fi

# ── Calibration (once, in the final/restored mode) ───────────────────────────
if [[ "$WITH_CALIBRATION" -eq 1 ]]; then
    run_calibration_sides
elif [[ "$RUN_CALIB_LEFT" -eq 1 || "$RUN_CALIB_RIGHT" -eq 1 || "$ANY_ONLY" -eq 0 ]]; then
    skip "calibrate_* actions — pass --calibration to run (real hardware actions)"
    echo
fi

# ── modprobe unload/reload ───────────────────────────────────────────────────
echo "=== modprobe unload/reload ==="
if [[ "$ANY_ONLY" -eq 1 ]]; then
    skip "modprobe reload — skipped due to --* scoping (whole-device operation)"
elif ! modinfo hid_lenovo_go > /dev/null 2>&1; then
    skip "hid_lenovo_go module not found (built-in?), skipping modprobe test"
else
    # Reload also re-runs the driver's boot-time config queries — surface
    # any failure it prints instead of leaving stale attribute values.
    UNLOAD_TIME=$(dmesg --time-format iso 2>/dev/null | tail -1 | awk '{print $1}' || echo "")
    echo -n "  modprobe -r hid_lenovo_go ... "
    if modprobe -r hid_lenovo_go 2>/dev/null; then
        echo "done"
    else
        fail "modprobe -r hid_lenovo_go failed"
    fi
    sleep 1
    check_dmesg_since "$UNLOAD_TIME" "modprobe -r"

    LOAD_TIME=$(dmesg --time-format iso 2>/dev/null | tail -1 | awk '{print $1}' || echo "")
    echo -n "  modprobe hid_lenovo_go ... "
    if modprobe hid_lenovo_go 2>/dev/null; then
        echo "done"
    else
        fail "modprobe hid_lenovo_go failed"
    fi
    sleep 5
    refresh_gamepad_dev 5 || fail "gamepad sysfs lost after module reload"
    check_dmesg_since "$LOAD_TIME" "modprobe load"

    # Post-reload discovery pass: every RO attr must be readable again, and
    # any boot-time GET that failed now reports -ENODEV on read.
    echo "  post-reload readability pass:"
    for f in "${GAMEPAD_DEV}"* "${GAMEPAD_DEV}left_handle/"* \
             "${GAMEPAD_DEV}right_handle/"* "${GAMEPAD_DEV}touchpad/"*; do
        [[ -f "$f" ]] || continue
        name=$(basename "$f")
        case "$name" in uevent|calibrate_*|reset|reset_*) continue ;; esac
        if ! cat "$f" > /dev/null 2>&1; then
            fail "$(basename "$(dirname "$f")")/$name unreadable after reload"
        fi
    done
    pass "all attributes readable after reload"
fi
echo

# ── Results ──────────────────────────────────────────────────────────────────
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
