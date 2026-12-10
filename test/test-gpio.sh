#!/bin/bash
# mirror-run-exempt: requires root access, gpiod tools, a loaded driver, physical GPIO, and loopback wiring.

# Require root privileges to access GPIO lines
if [ "$EUID" -ne 0 ]; then
	echo "Error: This script must be run as root to access GPIO lines."
	exit 1
fi

# Require installed gpiod
# apt install gpiod
if [ ! -x "$(command -v gpiodetect)" ]; then
	echo "Error: gpiod tools are not installed. Please install them to run this test."
	exit 1
fi

# For testing the GPIO functionality, we will use the gpiod tools to read and write to GPIO lines.
# Please ensure you have shorted the GPIO pins

# e.g., The target board has 8-bit GPIO lines
# pin0 <--> pin4
# pin1 <--> pin5
# pin2 <--> pin6
# pin3 <--> pin7

# e.g., Other target board has 16-bit GPIO lines
# pin0 <--> pin8
# pin1 <--> pin9
# pin2 <--> pin10
# pin3 <--> pin11
# ... and so on

# Identify the GPIO chip and number, by default it is named as "gpio"
echo "Identifying GPIO chip and lines"

GPIO_CHIP=$(gpiodetect | grep '\[gpio\]' | grep -oP 'gpiochip\d+')  # unchecked-ok: the next line's "[ -z "$GPIO_CHIP" ]" check already catches an empty extraction and exits 1
if [ -z "$GPIO_CHIP" ]; then
	echo "No GPIO chip found. Please check your GPIO setup."
	exit 1
fi
echo "Found GPIO chip: $GPIO_CHIP"

GPIO_LINES=$(gpiodetect | grep '\[gpio\]' | grep -oP 'gpiochip\d+.*\(\d+ lines\)' | grep -oP '\d+(?= lines)')  # unchecked-ok: the two checks right below (empty via "[ -z ]", zero via "[ -eq 0 ]") already tell an empty extraction apart from a real "0 lines" reading
if [ -z "$GPIO_LINES" ]; then
	echo "Error: could not read a GPIO line count from gpiodetect's output. Please check your GPIO setup."
	exit 1
fi
if [ "$GPIO_LINES" -eq 0 ]; then
	echo "No GPIO lines found. Please check your GPIO setup."
	exit 1
fi
echo "Found GPIO lines: $GPIO_LINES"

# gpioset has to HOLD the line while gpioget reads it back, and whether it does
# so on its own depends on which libgpiod is installed. v1 defaults to
# --mode=exit, "set values and exit immediately", so the line is released before
# the read and the input reads whatever its pull-up gives it -- a 1 where a 0 was
# driven, which is indistinguishable from a board whose loopback pair is broken.
# v1 therefore needs --mode=signal, "set values and wait for SIGINT or SIGTERM",
# which is exactly what the kill after each read sends. v2 holds the line until
# it is interrupted and has no --mode option at all, so it must be passed
# nothing. This variable was referenced by the four gpioset calls below from the
# day this script was written and never once assigned, so every run so far has
# used v1's default and reported a wiring fault it could not have measured.
#
# Asking gpioset for its own options settles which one is installed, rather than
# reading a version string: the option exists exactly where it is needed.
GPIOSET_HOLD=""
if gpioset --help 2>&1 | grep -q -- '--mode'; then  # unchecked-ok: the 'if' reads the pipeline's last stage, grep, which is exactly the test being made -- "does this gpioset have --mode"; a gpioset that cannot run at all answers no here and then fails loudly in the drive loop below
	GPIOSET_HOLD="--mode=signal"
fi
echo "Using gpioset hold: ${GPIOSET_HOLD:-none needed, this gpioset holds until interrupted}"


# Find out which lines the kernel will drive and which it will read. On a board
# whose GPIO bank belongs to the EC, each line's direction is fixed: the kernel
# refuses a request in the other direction with "Operation not supported", so the
# map is found by making the requests rather than assumed from the pin numbers.
# A line is readable when gpioget succeeds and drivable when gpioset holds its
# value for the probe; 124 is the timeout firing on a gpioset that kept the line,
# and 0 is one that set it and exited.
#
# The refusal is told apart by its text, and libgpiod prints the text of errno
# through strerror(), which follows the caller's locale: a bench logged in with
# a non-English LANG gets the refusal in another language, matches nothing here,
# and would see every EC-fixed line reported as a probe fault. Both probe calls
# therefore run with LC_ALL=C, which also overrides LANGUAGE, so the text is the
# English one the match below names.
#
# Only that one refusal means "the EC fixed this line". A request that fails any
# other way -- a line another process holds, a tool that cannot run -- says nothing
# about the line's direction, so it is recorded as a probe fault, and every pair
# that needs that request FAILS instead of being skipped. Skipping on any failure
# would let a bench where a line cannot be tested at all report success.
REFUSED="Operation not supported"
CAN_READ=""
CAN_DRIVE=""
declare -A READ_FAULT=()
declare -A DRIVE_FAULT=()
for ((i = 0; i < GPIO_LINES; i++)); do
	if msg=$(LC_ALL=C gpioget $GPIO_CHIP "$i" 2>&1 >/dev/null); then
		CAN_READ="${CAN_READ:+$CAN_READ }$i"
	elif [[ "$msg" != *"$REFUSED"* ]]; then
		msg="${msg%%$'\n'*}"
		READ_FAULT[$i]="${msg:-no error message}"
	fi
	msg=$(LC_ALL=C timeout 0.5 gpioset $GPIOSET_HOLD $GPIO_CHIP "$i=0" 2>&1 >/dev/null)  # unchecked-ok: the exit status is read on the next line; a refused request is the answer this probe records
	probe_rc=$?
	if [ "$probe_rc" -eq 0 ] || [ "$probe_rc" -eq 124 ]; then
		CAN_DRIVE="${CAN_DRIVE:+$CAN_DRIVE }$i"
	elif [[ "$msg" != *"$REFUSED"* ]]; then
		msg="${msg%%$'\n'*}"
		DRIVE_FAULT[$i]="${msg:-no error message}"
	fi
done
echo "Probed line directions: readable as input: ${CAN_READ:-none}; drivable as output: ${CAN_DRIVE:-none}"
PROBE_FAULTS=$((${#READ_FAULT[@]} + ${#DRIVE_FAULT[@]}))
for ((i = 0; i < GPIO_LINES; i++)); do
	if [ -n "${READ_FAULT[$i]+set}" ]; then
		echo "Probe fault: line $i could not be read: ${READ_FAULT[$i]}"
	fi
	if [ -n "${DRIVE_FAULT[$i]+set}" ]; then
		echo "Probe fault: line $i could not be driven: ${DRIVE_FAULT[$i]}"
	fi
done

is_listed() {
	# args: line, space-separated list. Succeeds when the line is in the list.
	case " $2 " in
	*" $1 "*) return 0 ;;
	esac
	return 1
}

# A line the kernel refused in one direction or both is fixed by the EC. A line
# whose request failed for another reason is not counted here: it is a probe
# fault above, and which direction it allows is not known.
DIRECTION_FIXED=0
for ((i = 0; i < GPIO_LINES; i++)); do
	refused_read=0
	refused_drive=0
	if ! is_listed "$i" "$CAN_READ" && [ -z "${READ_FAULT[$i]+set}" ]; then
		refused_read=1
	fi
	if ! is_listed "$i" "$CAN_DRIVE" && [ -z "${DRIVE_FAULT[$i]+set}" ]; then
		refused_drive=1
	fi
	if [ "$refused_read" -eq 1 ] || [ "$refused_drive" -eq 1 ]; then
		DIRECTION_FIXED=$((DIRECTION_FIXED + 1))
	fi
done
if [ "$DIRECTION_FIXED" -gt 0 ]; then
	echo "Direction mode: fixed by the EC -- $DIRECTION_FIXED of $GPIO_LINES line(s) allow only one direction; the directed tests run in the directions the kernel allows."
elif [ "$PROBE_FAULTS" -eq 0 ]; then
	echo "Direction mode: changeable -- every line can be read and driven, so every directed test runs."
else
	echo "Direction mode: not settled -- $PROBE_FAULTS request(s) failed for a reason other than a refused direction, listed above; the pairs that need them are reported FAILED."
fi

# Test each GPIO line pair in both directions: first half driving second half,
# then the reverse. gpioset is run in the background to hold the driven value
# while gpioget reads it, then killed to release the line before the next read.
# A directed test the probe ruled out is SKIPPED, not failed: the kernel refused
# that direction before any wiring could be measured. A directed test whose probe
# request failed for another reason is FAILED, because nothing ruled it out.
#
# A pair that does not follow is RECORDED rather than ending the run. Passing
# pairs establish that those paths work; they cannot verify the jumper or pins
# of a different pair. Listing both patterns lets the operator inspect the
# failed pair's wiring, mapping, and output path without losing that evidence.
HALF=$((GPIO_LINES / 2))
PAIRS_RUN=0
PAIRS_PASSED=0
PAIRS_SKIPPED=0
PAIRS_FAULTED=0
PAIRS_FAILED=""

drive_and_read() {
	# args: output pin, input pin, value to drive. Echoes what the input read,
	# or nothing when the read itself failed.
	local out="$1" in="$2" value="$3" got pid
	gpioset $GPIOSET_HOLD $GPIO_CHIP "$out=$value" &  # unchecked-ok: a gpioset that cannot drive leaves the input at its idle level, which is exactly the mismatch the caller then reports; its own stderr is on the console
	pid=$!
	sleep 0.1
	got=$(gpioget $GPIO_CHIP "$in" 2>/dev/null)  # unchecked-ok: a failed read yields an empty value, which the caller's comparison treats as a mismatch and names as "unreadable"
	kill "$pid" 2>/dev/null  # unchecked-ok: releasing the line; a gpioset that already exited is nothing to kill and the next iteration re-requests the line anyway
	wait "$pid" 2>/dev/null  # unchecked-ok: reaps the background gpioset, whose own status is not the measurement -- the value read above is
	printf '%s' "$got"
}

check_pair() {
	# args: output pin, input pin. Returns 0 when the input followed the output
	# to both values; otherwise prints what it actually read and returns 1.
	local out="$1" in="$2" low high
	low=$(drive_and_read "$out" "$in" 0)
	high=$(drive_and_read "$out" "$in" 1)

	if [ "$low" = "0" ] && [ "$high" = "1" ]; then
		return 0
	fi
	printf 'drove %s=0 and %s read %s; drove %s=1 and %s read %s' \
		"$out" "$in" "${low:-unreadable}" "$out" "$in" "${high:-unreadable}"
	return 1
}

run_direction() {
	# args: "forward" | "reverse". Walks every pair once in that direction.
	local direction="$1" i out in why
	for i in $(seq 0 $((HALF - 1))); do
		if [ "$direction" = "forward" ]; then
			out=$i
			in=$((i + HALF))
		else
			in=$i
			out=$((i + HALF))
		fi
		echo -n "Testing GPIO line pair: output=$out <--> input=$in ... "
		if [ -n "${DRIVE_FAULT[$out]+set}" ]; then
			why="line $out could not be driven: ${DRIVE_FAULT[$out]}"
		elif [ -n "${READ_FAULT[$in]+set}" ]; then
			why="line $in could not be read: ${READ_FAULT[$in]}"
		else
			why=""
		fi
		if [ -n "$why" ]; then
			echo "FAILED -- $why"
			PAIRS_FAULTED=$((PAIRS_FAULTED + 1))
			PAIRS_FAILED="${PAIRS_FAILED:+$PAIRS_FAILED; }$out->$in ($why)"
		elif ! is_listed "$out" "$CAN_DRIVE"; then
			echo "SKIPPED -- line $out cannot be driven: the kernel refused an output request"
			PAIRS_SKIPPED=$((PAIRS_SKIPPED + 1))
		elif ! is_listed "$in" "$CAN_READ"; then
			echo "SKIPPED -- line $in cannot be read: the kernel refused an input request"
			PAIRS_SKIPPED=$((PAIRS_SKIPPED + 1))
		else
			PAIRS_RUN=$((PAIRS_RUN + 1))
			if why=$(check_pair "$out" "$in"); then
				echo "PASSED"
				PAIRS_PASSED=$((PAIRS_PASSED + 1))
			else
				echo "FAILED -- $why"
				PAIRS_FAILED="${PAIRS_FAILED:+$PAIRS_FAILED; }$out->$in ($why)"
			fi
		fi
	done
}

run_direction forward
run_direction reverse

echo
if [ "$PAIRS_RUN" -eq 0 ] && [ "$PAIRS_FAULTED" -eq 0 ]; then
	echo "Error: no directed test could run -- no line the kernel can drive reaches a line it can read."
	echo "       Probed: readable as input: ${CAN_READ:-none}; drivable as output: ${CAN_DRIVE:-none}."
	echo "       Check which lines the EC lets the kernel drive and which it lets it read."
	exit 2
fi

if [ -z "$PAIRS_FAILED" ]; then
	echo "All $PAIRS_RUN GPIO line pair tests passed."
	if [ "$PAIRS_SKIPPED" -gt 0 ]; then
		echo "       $PAIRS_SKIPPED direction(s) skipped: the kernel refused that request, so no wiring was measured on it."
	fi
	exit 0
fi

if [ "$PAIRS_FAULTED" -gt 0 ]; then
	echo "Error: $PAIRS_FAULTED directed test(s) could not be set up: a line request failed for a reason other than a refused direction (see the Probe fault lines above)."
	echo "       $PAIRS_PASSED of $PAIRS_RUN directed line-pair tests that could be set up passed."
	echo "       $PAIRS_FAILED"
	exit 1
fi

if [ "$PAIRS_PASSED" -eq 0 ]; then
	echo "Error: no line pair responded, in either direction -- all $PAIRS_RUN failed."
	echo "       Every input stayed at its idle level whatever was driven at the"
	echo "       other end. Check the loopback jumpers, pin mapping, and output"
	echo "       signals. This test cannot assign a cause from input reads alone."
	echo "       $PAIRS_FAILED"
	exit 2
fi

echo "Error: $PAIRS_PASSED of $PAIRS_RUN directed line-pair tests passed."
echo "       These directed pairs did not follow the driven value:"
echo "       $PAIRS_FAILED"
echo "       Passing pairs confirm only their own paths. Check the jumpers, pin"
echo "       mapping, and output signals of each failed pair before assigning cause."
exit 1
