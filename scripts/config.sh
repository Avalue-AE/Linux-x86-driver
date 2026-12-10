#!/bin/bash

# Three forms:
#   config.sh <board.conf> <board.h>   validate the board file, write the header
#   config.sh --merged <board.conf>    print the board file as the build reads it,
#                                      with its CONFIG_BOARD_BASE folded in,
#                                      one value line per key (the last one) and
#                                      each value trimmed of blanks and of a
#                                      trailing comment
#   config.sh --base <board.conf>      print the base board's name, or nothing
#                                      when the file names no base
MERGED_ONLY=0
BASE_ONLY=0
if [ "$1" = "--merged" ]; then
    MERGED_ONLY=1
    CONF_FILE=$2
    OUT_FILE=
elif [ "$1" = "--base" ]; then
    MERGED_ONLY=1
    BASE_ONLY=1
    CONF_FILE=$2
    OUT_FILE=
else
    CONF_FILE=$1
    OUT_FILE=$2
fi
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

# A git checkout resolves the version from its tags. `.git` is a directory in
# a full clone and a file in a worktree or a submodule, so the test is -e. A
# tree with no .git of its own (a release tarball, a source download) reads
# the VERSION file written at packaging time, even when it is unpacked inside
# another repository, whose tags say nothing about this driver. If neither is
# available, say so explicitly rather than emitting an empty #define that
# reads as "no version" in support logs.
VERSION=
if [ -e "$SCRIPT_DIR/../.git" ]; then
    VERSION=`git -C "$SCRIPT_DIR" describe --tags 2>/dev/null`
fi
if [ -z "$VERSION" ] && [ -f "$SCRIPT_DIR/../VERSION" ]; then
    VERSION=$(cat "$SCRIPT_DIR/../VERSION")
fi
VERSION=${VERSION:-unknown}

DATE=$(date +"%Y-%m-%d")

if [ -z "$CONF_FILE" ] || { [ "$MERGED_ONLY" -eq 0 ] && [ -z "$OUT_FILE" ]; }; then
    echo "[CONFIG]: Usage: $0 <path_to_conf> <path_to_header>"
    echo "[CONFIG]:        $0 --merged <path_to_conf>"
    echo "[CONFIG]:        $0 --base <path_to_conf>"
    exit 1
fi

if [ ! -f "$CONF_FILE" ]; then
    echo "[CONFIG]: Error: Config file $CONF_FILE not found."
    exit 1
fi

# A subsystem's whole-group _NUM / _MAP keys (as opposed to a per-channel
# _ENABLE key) are not optional: the kernel build reads them straight into a
# C array initializer, so a missing one fails 200 lines into the compiler
# with "excess elements in array initializer" instead of naming the board
# file and the key. Catch it here, before any compiler runs, but only for a
# subsystem the board really builds -- both its DEVICE and CHIPSET keys
# non-empty, the same pair the Makefile's own guard tests.
strip_trailing_comment() {
    # A comment may follow a value on the same line ("value  # note").
    # Cut at the first unquoted '#'; a '#' inside a double-quoted string
    # (a LABEL value) or a single-quoted char literal ('#') is data, not a
    # comment, so it survives.
    local v="$1" out="" in_dq=0 in_sq=0 ch i
    for ((i = 0; i < ${#v}; i++)); do
        ch="${v:$i:1}"
        if [ "$ch" = '"' ] && [ "$in_sq" -eq 0 ]; then
            in_dq=$((1 - in_dq))
        elif [ "$ch" = "'" ] && [ "$in_dq" -eq 0 ]; then
            in_sq=$((1 - in_sq))
        elif [ "$ch" = '#' ] && [ "$in_dq" -eq 0 ] && [ "$in_sq" -eq 0 ]; then
            break
        fi
        out+="$ch"
    done
    # printf, not echo: an unquoted value that is exactly "-n", "-e" or
    # "-E" is a valid config value, not an echo option, and plain `echo`
    # cannot tell the difference -- it swallows the value and this
    # function's caller captures an empty string instead.
    printf '%s\n' "$out"
}

# Leading/trailing whitespace trim with no external process: a bash-only
# equivalent of `sed 's/^[[:space:]]*//;s/[[:space:]]*$//'`.
trim_ws() {
    local v="$1"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}

# A board file may name another board whose hardware it shares:
#   CONFIG_BOARD_BASE="ECM-TWL"
# A box PC built on an SBC carries the SBC's EC, sensors and GPIO; only the
# DMI board_name the build selects by differs, and sometimes what the
# enclosure leaves unwired. The base file holds the hardware once, so a
# register fix on the SBC reaches every product built on it; a copy drifts.
#
# The merged view is this file's own lines first, then every base line whose
# key this file does not set -- a key set in both takes this file's value,
# and this file's own '# STATUS:' banner is the first one a reader meets. Of
# a key one file sets twice, the view keeps the last line only.
# Only one level: a base that names a base of its own is refused, so every
# value of a board is found in at most two files. The Makefile and Kbuild
# read the same two files in the same precedence (scripts/board-conf.mk).
conf_line_key() {
    # The key a value line assigns; nothing for a comment or a blank line.
    local line="$1"
    [[ "$line" =~ ^[[:space:]]*# ]] && return 0
    [[ "$line" == *=* ]] || return 0
    trim_ws "${line%%=*}"
}

conf_board_base() {
    # The CONFIG_BOARD_BASE a board file sets, quotes removed; empty if none.
    local file="$1" line value=""
    while IFS= read -r line || [ -n "$line" ]; do
        [ "$(conf_line_key "$line")" = "CONFIG_BOARD_BASE" ] || continue
        value=$(strip_trailing_comment "${line#*=}")
        value=$(trim_ws "$value")
        value="${value#\"}"
        value="${value%\"}"
    done < "$file"
    printf '%s' "$value"
}

CONF_READ="$CONF_FILE"
CONF_DESC="$CONF_FILE"
BOARD_BASE=$(conf_board_base "$CONF_FILE")
if [ -n "$BOARD_BASE" ]; then
    BASE_FILE="$(dirname "$CONF_FILE")/$BOARD_BASE.conf"
    if [ "$(basename "$CONF_FILE" .conf)" = "$BOARD_BASE" ]; then
        echo "[CONFIG]: Error: $CONF_FILE sets CONFIG_BOARD_BASE to its own name."
        exit 1
    fi
    if [ ! -f "$BASE_FILE" ]; then
        echo "[CONFIG]: Error: $CONF_FILE sets CONFIG_BOARD_BASE=\"$BOARD_BASE\" but $BASE_FILE does not exist."
        exit 1
    fi
    if [ -n "$(conf_board_base "$BASE_FILE")" ]; then
        echo "[CONFIG]: Error: $CONF_FILE inherits $BASE_FILE, which sets CONFIG_BOARD_BASE itself."
        echo "[CONFIG]:        A base board file holds the hardware in full; point $CONF_FILE at the board that does."
        exit 1
    fi
    CONF_READ=$(mktemp) || {
        echo "[CONFIG]: Error: could not create a scratch file to merge $CONF_FILE with $BASE_FILE."
        exit 1
    }
    trap 'rm -f "$CONF_READ"' EXIT
    declare -A OWN_KEY
    while IFS= read -r line || [ -n "$line" ]; do
        printf '%s\n' "$line"
        key=$(conf_line_key "$line")
        [ -n "$key" ] && OWN_KEY["$key"]=1
    done < "$CONF_FILE" > "$CONF_READ"
    while IFS= read -r line || [ -n "$line" ]; do
        key=$(conf_line_key "$line")
        [ -n "$key" ] && [ -n "${OWN_KEY[$key]}" ] && continue
        printf '%s\n' "$line"
    done < "$BASE_FILE" >> "$CONF_READ"
    CONF_DESC="$CONF_FILE (base $BASE_FILE)"
fi

# The base name as every reader here takes it: trailing comment, whitespace
# and quotes removed, and only after the refusals above have passed.
if [ "$BASE_ONLY" -eq 1 ]; then
    [ -n "$BOARD_BASE" ] && printf '%s\n' "$BOARD_BASE"
    exit 0
fi

# One value line per key. make takes the last line of a key a file sets twice,
# so the view that --merged prints and both header loops read keeps that line
# alone; two #define lines of one key with different values do not compile.
# The fold above has already left out each base line whose key the board file
# sets, so the board file's last line wins over both.
#
# KEY_OF_LINE finds the key conf_line_key finds -- none in a comment, indented
# or not, a blank line or a line with no '=' -- without starting a process for
# each line of the file.
KEY_OF_LINE='^[[:space:]]*([^#=[:space:]]([^=]*[^=[:space:]])?)[[:space:]]*='
mapfile -t VIEW < "$CONF_READ" || {
    echo "[CONFIG]: Error: could not read $CONF_DESC."
    exit 1
}
declare -A LINE_OF_KEY
REPEATED=0
for i in "${!VIEW[@]}"; do
    [[ "${VIEW[i]}" =~ $KEY_OF_LINE ]] || continue
    key=${BASH_REMATCH[1]}
    if [ -n "${LINE_OF_KEY[$key]}" ]; then
        unset "VIEW[${LINE_OF_KEY[$key]}]"
        REPEATED=1
    fi
    LINE_OF_KEY["$key"]=$i
done
if [ "$REPEATED" -eq 1 ]; then
    # With no base the view is still the board file itself, which stays as it is.
    if [ "$CONF_READ" = "$CONF_FILE" ]; then
        CONF_READ=$(mktemp) || {
            echo "[CONFIG]: Error: could not create a scratch file for $CONF_DESC with each key once."
            exit 1
        }
        trap 'rm -f "$CONF_READ"' EXIT
    fi
    printf '%s\n' "${VIEW[@]}" > "$CONF_READ" || {
        echo "[CONFIG]: Error: could not write $CONF_DESC with each key once."
        exit 1
    }
fi

# Other scripts ask what a board declares by matching lines of this view, so a
# value line leaves here as KEY=VALUE with the value the header is written from:
# no blank around it and no comment after it. Comment and blank lines pass as
# they are; they carry the '# STATUS:' banner.
if [ "$MERGED_ONLY" -eq 1 ]; then
    # A comment, a blank line, or a value line with nothing to trim. These go
    # out untouched, without the subshells the trimming below starts per line.
    as_is='^([[:space:]]*(#.*)?|[A-Za-z0-9_]+=([^#[:space:]]([^#]*[^#[:space:]])?)?)$'
    while IFS= read -r line || [ -n "$line" ]; do
        if ! [[ "$line" =~ $as_is ]]; then
            key=$(conf_line_key "$line")
            if [ -n "$key" ]; then
                value=$(strip_trailing_comment "${line#*=}")
                line="$key=$(trim_ws "$value")"
            fi
        fi
        printf '%s\n' "$line" || exit 1
    done < "$CONF_READ"
    exit $?
fi

declare -A CONF_VALUE
# `read` returns non-zero on a last line with no final newline, with the line
# already in the variables, so both header-path loops test for that line too.
# Each trims a key before it tests it: an indented comment or a line of blanks
# sets nothing, and an indented MAKE_* line is still a MAKE_* line. Only a key
# with a blank at one end starts a trim_ws process, which most lines of a board
# file do not need.
while IFS='=' read -r ckey cvalue || [ -n "$ckey" ]; do
    [[ "$ckey" == [[:space:]]* || "$ckey" == *[[:space:]] ]] && ckey=$(trim_ws "$ckey")
    [[ "$ckey" =~ ^#.*$ ]] && continue
    [[ -z "$ckey" ]] && continue
    cvalue=$(strip_trailing_comment "$cvalue")
    cvalue=$(trim_ws "$cvalue")
    CONF_VALUE["$ckey"]="$cvalue"
done < "$CONF_READ"

count_map_elements() {
    # Top-level element count of a MAP's brace body: commas at brace/bracket/
    # paren depth 0, plus one; an empty body counts 0. A macro call with its
    # own commas inside parentheses (F81966_HWM_REG_VOL(0, 1)) is one element.
    local body="$1" depth=0 count=0 ch i
    # trim_ws, not a piped sed: a piped external command's own exit status
    # went unchecked here, so a failing sed silently made this function
    # return 0 as if the body were empty -- and the caller reports that as
    # "$MAP has 0 element(s)", blaming a board file that is correct
    # trim_ws is a bash builtin with no external
    # process to fail.
    body=$(trim_ws "$body")
    if [ -z "$body" ]; then
        echo 0
        return
    fi
    # A trailing comma before the closing brace ({ A, B, }) is ordinary,
    # legal C and names no extra element.
    [[ "$body" == *, ]] && body="${body%,}"
    body=$(trim_ws "$body")
    if [ -z "$body" ]; then
        echo 0
        return
    fi
    count=1
    for ((i = 0; i < ${#body}; i++)); do
        ch="${body:$i:1}"
        case "$ch" in
        '{' | '[' | '(') depth=$((depth + 1)) ;;  # unchecked-ok: '|' here separates case patterns, not a shell pipe -- no command runs on this line
        '}' | ']' | ')') depth=$((depth - 1)) ;;  # unchecked-ok: same case-pattern alternation as the line above, not a pipe
        ',') [ "$depth" -eq 0 ] && count=$((count + 1)) ;;
        esac
    done
    echo "$count"
}

require_group_keys() {
    local subsys="$1" device_key="$2" chipset_key="$3"
    shift 3
    [ -z "${CONF_VALUE[$device_key]}" ] && return 0
    [ -z "${CONF_VALUE[$chipset_key]}" ] && return 0
    local key
    for key in "$@"; do
        if [ -z "${CONF_VALUE[$key]}" ]; then
            echo "[CONFIG]: Error: $CONF_DESC builds '$subsys' ($device_key=${CONF_VALUE[$device_key]}, $chipset_key=${CONF_VALUE[$chipset_key]}) but does not set $key."
            echo "[CONFIG]:        Every subsystem a board builds must set its _NUM and _MAP keys."
            exit 1
        fi
    done
    # _NUM / _MAP count check: for each _NUM key in this call whose _MAP
    # partner is also in this call (both already confirmed present above),
    # the declared count must equal the map's own top-level element count --
    # a mismatch compiles today and fails 200 lines in with "excess elements
    # in array initializer". A _MAP value that does not parse as { ... } is
    # named and counted as not gradable rather than silently skipped or
    # made to crash the script -- an unforeseen form must never go quiet.
    local pairs_checked=0 not_gradable=0
    for key in "$@"; do
        [[ "$key" == *_NUM ]] || continue
        local map_key="${key%_NUM}_MAP" has_map=0 k2
        for k2 in "$@"; do [ "$k2" = "$map_key" ] && has_map=1; done
        [ "$has_map" -eq 1 ] || continue
        local map_value="${CONF_VALUE[$map_key]}"
        if ! [[ "$map_value" =~ ^\{.*\}$ ]]; then
            echo "[CONFIG]: Note: $CONF_DESC sets $map_key=$map_value, which this guard cannot read as a { ... } map; not gradable, skipping the count check for $key/$map_key."
            not_gradable=$((not_gradable + 1))
            continue
        fi
        local body="${map_value#\{}"
        body="${body%\}}"
        local declared="${CONF_VALUE[$key]}" counted
        counted=$(count_map_elements "$body")
        pairs_checked=$((pairs_checked + 1))
        if ! [[ "$declared" =~ ^[0-9]+$ ]] || [ "$declared" -ne "$counted" ]; then
            echo "[CONFIG]: Error: $CONF_DESC sets $key=$declared but $map_key has $counted element(s)."
            echo "[CONFIG]:        The declared count and the map's element count must match, or the compiler fails 200 lines in with 'excess elements in array initializer'."
            exit 1
        fi
    done
    echo "[CONFIG]: Verified $pairs_checked _NUM/_MAP pair(s) for '$subsys' ($not_gradable not gradable)."
}

require_group_keys hwm MAKE_HWM_DEVICE MAKE_HWM_CHIPSET \
    CONFIG_HWM_CHIPSET \
    CONFIG_HWM_VOLTAGE_NUM CONFIG_HWM_VOLTAGE_MAP \
    CONFIG_HWM_TEMPERATURE_NUM CONFIG_HWM_TEMPERATURE_MAP \
    CONFIG_HWM_FAN_NUM CONFIG_HWM_FAN_MAP \
    CONFIG_HWM_PWM_NUM CONFIG_HWM_PWM_MAP

require_group_keys gpio MAKE_GPIO_DEVICE MAKE_GPIO_CHIPSET \
    CONFIG_GPIO_PIN_NUM CONFIG_GPIO_PIN_MAP

require_group_keys misc MAKE_MISC_DEVICE MAKE_MISC_CHIPSET \
    CONFIG_MISC_NUM CONFIG_MISC_MAP

# The EC GPIO HALs (src/hal/ec/ite_gpio.c, src/hal/ec/csec2010_gpio.c) read
# their register addresses straight from CONFIG_GPIO_* keys with no safe
# fallback: unlike a _NUM/_MAP omission, a missing register key still
# compiles, and the driver then reads or writes whichever address it happens
# to resolve -- on real hardware, not this board's own EC. So the board file
# must name every register CONFIG_GPIO_DIR_FIXED's mode uses, and this stops
# the build before any compiler runs. The CSEC2010 HAL implements only the
# fixed-direction model, so a csec2010 board must set CONFIG_GPIO_DIR_FIXED=1.
require_ec_gpio_keys() {
    [ "${CONF_VALUE[MAKE_GPIO_DEVICE]}" != "ec" ] && return 0
    local chipset="${CONF_VALUE[MAKE_GPIO_CHIPSET]}"
    [ "$chipset" != "ite" ] && [ "$chipset" != "csec2010" ] && return 0
    local what="MAKE_GPIO_DEVICE=ec, MAKE_GPIO_CHIPSET=$chipset"
    local dir_fixed="${CONF_VALUE[CONFIG_GPIO_DIR_FIXED]}"
    if [ -z "$dir_fixed" ]; then
        echo "[CONFIG]: Error: $CONF_DESC builds 'gpio' ($what) but does not set CONFIG_GPIO_DIR_FIXED."
        echo "[CONFIG]:        Every EC GPIO board must set CONFIG_GPIO_DIR_FIXED (0 or 1) to pick its register layout."
        exit 1
    fi
    if [ "$dir_fixed" != "0" ] && [ "$dir_fixed" != "1" ]; then
        echo "[CONFIG]: Error: $CONF_DESC sets CONFIG_GPIO_DIR_FIXED=$dir_fixed, but this key must be 0 or 1."
        echo "[CONFIG]:        0 selects the configurable-direction model, 1 the fixed split-bank model."
        exit 1
    fi
    if [ "$chipset" = "csec2010" ] && [ "$dir_fixed" != "1" ]; then
        echo "[CONFIG]: Error: $CONF_DESC sets CONFIG_GPIO_DIR_FIXED=$dir_fixed, but the csec2010 GPIO HAL implements only CONFIG_GPIO_DIR_FIXED=1."
        echo "[CONFIG]:        Set CONFIG_GPIO_DIR_FIXED=1 with CONFIG_GPIO_DIR_MASK naming the output pins."
        exit 1
    fi
    local key
    for key in CONFIG_GPIO_REG_INPUT CONFIG_GPIO_REG_OUTPUT; do
        if [ -z "${CONF_VALUE[$key]}" ]; then
            echo "[CONFIG]: Error: $CONF_DESC builds 'gpio' ($what) but does not set $key."
            echo "[CONFIG]:        Every EC GPIO board must set its own register addresses; there is no safe default."
            exit 1
        fi
    done
    if [ "$dir_fixed" = "1" ]; then
        key=CONFIG_GPIO_DIR_MASK
    else
        key=CONFIG_GPIO_REG_DIRECTION
    fi
    if [ -z "${CONF_VALUE[$key]}" ]; then
        echo "[CONFIG]: Error: $CONF_DESC builds 'gpio' ($what, CONFIG_GPIO_DIR_FIXED=$dir_fixed) but does not set $key."
        echo "[CONFIG]:        Every EC GPIO board must set the register its own CONFIG_GPIO_DIR_FIXED mode uses."
        exit 1
    fi
}

require_ec_gpio_keys

# The csec2010 watchdog (src/hal/ec/csec2010_wdt.c) reads its register addresses
# straight from CONFIG_WDT_* keys with no safe fallback, for the same reason as
# require_ec_gpio_keys above. Its 16-bit values go through csec2010_read16 and
# csec2010_write16, which take the low byte's address and use the next address
# for the high byte, so each HIGH key must sit directly above its LOW key.
# CONFIG_WDT_ENABLE may be 0: that board has no enable register.
require_ec_wdt_keys() {
    [ "${CONF_VALUE[MAKE_WDT_DEVICE]}" != "ec" ] && return 0
    [ "${CONF_VALUE[MAKE_WDT_CHIPSET]}" != "csec2010" ] && return 0
    local what="MAKE_WDT_DEVICE=ec, MAKE_WDT_CHIPSET=csec2010"
    local key
    for key in CONFIG_WDT_TIMEOUT_LOW CONFIG_WDT_TIMEOUT_HIGH CONFIG_WDT_ENABLE \
        CONFIG_WDT_TIMER_LOW CONFIG_WDT_TIMER_HIGH; do
        if [ -z "${CONF_VALUE[$key]}" ]; then
            echo "[CONFIG]: Error: $CONF_DESC builds 'wdt' ($what) but does not set $key."
            echo "[CONFIG]:        Every csec2010 watchdog board must set its own register addresses; there is no safe default."
            exit 1
        fi
        if ! [[ "${CONF_VALUE[$key]}" =~ ^(0x[0-9A-Fa-f]+|0)$ ]]; then
            echo "[CONFIG]: Error: $CONF_DESC sets $key=${CONF_VALUE[$key]}, but it must be a hex literal (0x??), or 0 for CONFIG_WDT_ENABLE."
            exit 1
        fi
    done
    if [ $((${CONF_VALUE[CONFIG_WDT_TIMEOUT_LOW]} + 1)) -ne $((${CONF_VALUE[CONFIG_WDT_TIMEOUT_HIGH]})) ]; then
        echo "[CONFIG]: Error: $CONF_DESC sets CONFIG_WDT_TIMEOUT_HIGH=${CONF_VALUE[CONFIG_WDT_TIMEOUT_HIGH]} but CONFIG_WDT_TIMEOUT_LOW=${CONF_VALUE[CONFIG_WDT_TIMEOUT_LOW]}."
        echo "[CONFIG]:        The high byte must sit at the address directly above the low byte."
        exit 1
    fi
    if [ $((${CONF_VALUE[CONFIG_WDT_TIMER_LOW]} + 1)) -ne $((${CONF_VALUE[CONFIG_WDT_TIMER_HIGH]})) ]; then
        echo "[CONFIG]: Error: $CONF_DESC sets CONFIG_WDT_TIMER_HIGH=${CONF_VALUE[CONFIG_WDT_TIMER_HIGH]} but CONFIG_WDT_TIMER_LOW=${CONF_VALUE[CONFIG_WDT_TIMER_LOW]}."
        echo "[CONFIG]:        The high byte must sit at the address directly above the low byte."
        exit 1
    fi
}

require_ec_wdt_keys

# The SMBus host protocol reads its bus address straight from CONFIG_SMBUS_*
# keys with no safe fallback: a missing key still compiles, and the driver
# then talks to whichever address src/hal/smb/smb.h used to default to -- on
# real hardware, not this board's own bus. So any board that builds a
# subsystem over the smb HAL must name its own base port and slave addresses,
# and this stops the build before any compiler runs.
require_smb_addr_keys() {
    local subsys hit=""
    for subsys in GPIO HWM MISC; do
        local device_key="MAKE_${subsys}_DEVICE"
        local chipset_key="MAKE_${subsys}_CHIPSET"
        if [ "${CONF_VALUE[$device_key]}" = "smb" ] && [ -n "${CONF_VALUE[$chipset_key]}" ]; then
            hit="$subsys ($device_key=smb, $chipset_key=${CONF_VALUE[$chipset_key]})"
            break
        fi
    done
    [ -z "$hit" ] && return 0
    local key
    for key in CONFIG_SMBUS_BASE_PORT CONFIG_SMBUS_SLAVE_ADDR1 CONFIG_SMBUS_SLAVE_ADDR2; do
        if [ -z "${CONF_VALUE[$key]}" ]; then
            echo "[CONFIG]: Error: $CONF_DESC builds '$hit' over the smb HAL but does not set $key."
            echo "[CONFIG]:        Every board on the SMBus host protocol must name its own bus address; there is no safe default."
            exit 1
        fi
    done
}

require_smb_addr_keys

# The four chip HALs (src/hal/ec/ite.c, src/hal/ec/csec2010.c,
# src/hal/sio/f81966.c, src/hal/sio/nct61x6d.c) each read the board's declared
# chip id from CONFIG_CHIPID with no safe fallback: a missing key still
# compiles, and the HAL's own build-time check then has nothing to compare the
# probed id against. So any board that builds a subsystem over one of these
# four chip HALs must name its own chip id, and this stops the build before any
# compiler runs.
require_chip_id_key() {
    local subsys hit=""
    for subsys in WDT HWM GPIO MISC; do
        local device_key="MAKE_${subsys}_DEVICE"
        local chipset_key="MAKE_${subsys}_CHIPSET"
        local device="${CONF_VALUE[$device_key]}"
        local chipset="${CONF_VALUE[$chipset_key]}"
        if [ "$device" = "ec" ] && [ "$chipset" = "ite" ]; then
            hit="$subsys ($device_key=ec, $chipset_key=ite)"
            break
        fi
        if [ "$device" = "ec" ] && [ "$chipset" = "csec2010" ]; then
            hit="$subsys ($device_key=ec, $chipset_key=csec2010)"
            break
        fi
        if [ "$device" = "sio" ] && [ "$chipset" = "f81966" ]; then
            hit="$subsys ($device_key=sio, $chipset_key=f81966)"
            break
        fi
        if [ "$device" = "sio" ] && [ "$chipset" = "nct61x6d" ]; then
            hit="$subsys ($device_key=sio, $chipset_key=nct61x6d)"
            break
        fi
    done
    [ -z "$hit" ] && return 0
    if [ -z "${CONF_VALUE[CONFIG_CHIPID]}" ] || ! [[ "${CONF_VALUE[CONFIG_CHIPID]}" =~ ^0x[0-9A-Fa-f]+$ ]]; then
        echo "[CONFIG]: Error: $CONF_DESC builds '$hit' over a chip HAL but does not set CONFIG_CHIPID to a hex literal (0x????)."
        echo "[CONFIG]:        Every board on the ite / csec2010 / f81966 / nct61x6d chip HALs must name its own chip id as 0x<hex>; there is no safe default."
        exit 1
    fi
}

require_chip_id_key

# An earlier finding: a voltage channel can be labelled as a board input rail (VIN /
# VIN_L / DCIN) while its divider resistors are both left at 0. With
# R1=R2=0, src/hal/ec/ite_hwm.c skips the divider math entirely and reports
# the raw ADC counts as if they were the finished voltage -- exactly what
# happened on ECM-WHL/EPC-WHL: bench VIN read 1.12V on a 12V board. This
# is a REPORT, never a build failure: DIMM/Threm_*/5V/VRTC/etc
# rails legitimately carry R1=R2=0 too, so the check is scoped to labels
# that specifically claim to be a board input rail, and a board file can
# silence one channel deliberately (see undivided_channel_is_annotated()).
# The comment that silences a channel belongs to one line: the _ENABLE line the
# build takes, which is the board file's last line setting that key, or the
# base's last one when the board file sets none. Only the comment block directly
# above that line, in that line's own file, counts. So this reads the two files
# and not $CONF_READ, where a line that is left out leaves its comments above
# another key.
undivided_channel_is_annotated() {
    local key="CONFIG_HWM_VOLTAGE_$1_ENABLE" file line marked found=
    for file in "$CONF_FILE" ${BOARD_BASE:+"$BASE_FILE"}; do
        marked=0
        while IFS= read -r line || [ -n "$line" ]; do
            if [[ "$line" =~ ^[[:space:]]*# ]]; then
                [[ "$line" == *UNDIVIDED-ON-PURPOSE* ]] && marked=1
                continue
            fi
            [[ "$line" =~ $KEY_OF_LINE && "${BASH_REMATCH[1]}" == "$key" ]] && found=$marked
            marked=0
        done < "$file"
        [ -n "$found" ] && break
    done
    [ "$found" = 1 ]
}

report_undivided_input_rail() {
    [ -z "${CONF_VALUE[MAKE_HWM_DEVICE]}" ] && return 0
    [ -z "${CONF_VALUE[MAKE_HWM_CHIPSET]}" ] && return 0
    local key n channels=()
    for key in "${!CONF_VALUE[@]}"; do
        [[ "$key" =~ ^CONFIG_HWM_VOLTAGE_([0-9]+)_LABEL$ ]] && channels+=("${BASH_REMATCH[1]}")
    done
    [ "${#channels[@]}" -eq 0 ] && return 0
    local sorted label label_upper r1 r2
    sorted=$(printf '%s\n' "${channels[@]}" | sort -n) || {
        echo "[CONFIG]: Error: $CONF_DESC: failed to sort voltage channel numbers."
        exit 1
    }
    for n in $sorted; do
        label="${CONF_VALUE[CONFIG_HWM_VOLTAGE_${n}_LABEL]}"
        # CONF_VALUE for a _LABEL key still carries its surrounding double
        # quotes literally; strip them before comparing.
        label="${label%\"}"
        label="${label#\"}"
        label_upper="${label^^}"
        case "$label_upper" in
        VIN | VIN_L | DCIN) ;;  # unchecked-ok: '|' separates case patterns naming the input-rail labels, not a shell pipe -- no command runs on this line
        *) continue ;;
        esac
        r1="${CONF_VALUE[CONFIG_HWM_VOLTAGE_${n}_R1]}"
        r2="${CONF_VALUE[CONFIG_HWM_VOLTAGE_${n}_R2]}"
        [ "$r1" = "0" ] && [ "$r2" = "0" ] || continue
        undivided_channel_is_annotated "$n" && continue
        echo "[CONFIG]: Report: $CONF_DESC channel $n label \"$label\" has R1=0 and R2=0 -- reads the raw ADC value as the voltage on a rail whose label names a board input (VIN/VIN_L/DCIN). Set real R1/R2 from the schematic, or add a \"# UNDIVIDED-ON-PURPOSE: <why>\" comment line immediately above its _ENABLE key if this is deliberate."
    done
}

report_undivided_input_rail

mkdir -p "$(dirname "$OUT_FILE")" || {
    echo "[CONFIG]: Error: could not create the output directory for $OUT_FILE."
    exit 1
}

echo "[CONFIG]: Generating $OUT_FILE from $CONF_DESC ..."


cat <<EOF > "$OUT_FILE"
/** 
 * ==============================
 * Auto-generated from $CONF_DESC
 * DO NOT EDIT DIRECTLY
 * Generated at $DATE Driver v$VERSION
 * ==============================
 */
 
#ifndef __CONFIGS_BOARD_CONFIG_H__
#define __CONFIGS_BOARD_CONFIG_H__

#define CONFIG_DRIVER_VERSION "$VERSION"

EOF

while IFS='=' read -r key value || [ -n "$key" ]; do
    # Trim first, so every test below reads the key itself
    [[ "$key" == [[:space:]]* || "$key" == *[[:space:]] ]] && key=$(trim_ws "$key")

    # Skip comments and empty lines
    [[ "$key" =~ ^#.*$ ]] && continue
    [[ -z "$key" ]] && continue

    # Skip MAKE_* variables (they are only for Makefile, not for C headers)
    [[ "$key" =~ ^MAKE_ ]] && continue

    # Trim the value
    value=$(strip_trailing_comment "$value")
    value=$(trim_ws "$value")
    
    # Check if value is a single-quoted character literal (e.g., 'A')
    _re="^'.'$"
    if [[ "$value" =~ $_re ]]; then
        echo "#define $key $value" >> "$OUT_FILE"

    # Check if value is already double-quoted (e.g., "ECM-ASL") — emit as-is
    elif [[ "$value" =~ ^\".*\"$ ]]; then
        echo "#define $key $value" >> "$OUT_FILE"

    # Check if value is a hex number
    elif [[ "$value" =~ ^0x[0-9A-Fa-f]+$ ]]; then
        echo "#define $key $value" >> "$OUT_FILE"

    # Check if value is an integer
    elif [[ "$value" =~ ^[0-9]+$ ]]; then
        echo "#define $key $value" >> "$OUT_FILE"

    # Check if value is a C macro/function call with parentheses (e.g., F81966_HWM_REG_VOL(0))
    elif [[ "$value" =~ ^[A-Z_][A-Z0-9_]*\(.*\)$ ]]; then
        echo "#define $key $value" >> "$OUT_FILE"

    # Check if value is an array (starts with { and ends with })
    elif [[ "$value" =~ ^\{.*\}$ ]]; then
        echo "#define $key $value" >> "$OUT_FILE"
    
    # Check if key ends with _MAP or _CONFIG (array-like, no quotes)
    elif [[ "$key" =~ _(MAP|CONFIG)$ ]]; then  # unchecked-ok: '|' is inside a quoted =~ regex group (MAP|CONFIG), not a shell pipe -- [[ ]] has no pipe stage to check
        echo "#define $key $value" >> "$OUT_FILE"
    
    # Otherwise, treat as string (add quotes)
    else
        echo "#define $key \"$value\"" >> "$OUT_FILE"
    fi
done < "$CONF_READ"

echo -e "\n#endif /** __CONFIGS_BOARD_CONFIG_H__ */" >> "$OUT_FILE"

echo "[CONFIG]: Done."