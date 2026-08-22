#!/bin/sh
#
# Create a virtual null-modem cable for MartyPC's serial bridge on macOS.
#
# macOS has no com0com equivalent, and its serial port enumeration only reports
# real hardware, so a pair of pseudo-terminals is the way to get host data into a
# guest serial port. This script wires two ptys together: give one end to
# MartyPC's serial bridge, and write to the other end from any host tool.
#
# Usage: ./serial_pty_macos.sh [emulator-side path] [your-side path]
#
# The two ends are deliberately named so the obvious one is the one you want:
# attach to /tmp/martypc-com1, and leave the '-emulator' end to MartyPC. Opening
# the emulator's end yourself is the classic way to break this - two readers on
# one pty split the incoming bytes, and a terminal in a tight read loop wins
# essentially every time, so the guest receives nothing.
#
# Leave socat running for as long as you need the link. Start order does not
# matter: the paths below are symlinks that point at a different device on every
# socat run, and MartyPC's bridge notices that and reconnects on its own.

set -eu

GUEST_PORT="${1:-/tmp/martypc-com1-emulator}"
HOST_PORT="${2:-/tmp/martypc-com1}"

if ! command -v socat >/dev/null 2>&1; then
    echo "error: socat not found. Install it with 'brew install socat'." >&2
    exit 1
fi

# Start socat in the background so we can prove the link works before handing it
# over. A pty pair that is up but not relaying looks identical to a working one
# from the guest's side - the bytes just vanish - so check it here instead.
#
# 'raw' and 'echo=0' are both required: without them the line discipline rewrites
# CR to LF and echoes each side's output straight back at it.
socat -d -d \
    pty,raw,echo=0,link="${GUEST_PORT}" \
    pty,raw,echo=0,link="${HOST_PORT}" &
SOCAT_PID=$!
trap 'kill $SOCAT_PID 2>/dev/null' EXIT INT TERM

i=0
while [ ! -e "${HOST_PORT}" ] && [ $i -lt 50 ]; do
    i=$((i + 1))
    sleep 0.1
done
if [ ! -e "${HOST_PORT}" ]; then
    echo "error: socat did not create ${HOST_PORT}." >&2
    exit 1
fi

PROBE=$(mktemp)
cat "${HOST_PORT}" > "$PROBE" &
PROBE_PID=$!
sleep 0.5
printf 'MARTYPC_PROBE\r' > "${GUEST_PORT}"
sleep 0.5
kill $PROBE_PID 2>/dev/null
if ! grep -q MARTYPC_PROBE "$PROBE"; then
    rm -f "$PROBE"
    echo "error: the pty pair is up but not relaying. Kill any stale socat" >&2
    echo "       ('pkill socat') and run this script again." >&2
    exit 1
fi
rm -f "$PROBE"

# Watch for anything other than socat and MartyPC opening the guest end. A
# terminal attached there competes with the emulator for incoming bytes and sees
# none of the outgoing ones, which looks exactly like a broken link.
watch_guest_end () {
    warned=""
    while :; do
        sleep 5
        intruders=""
        for pid in $(lsof -t "${GUEST_PORT}" 2>/dev/null); do
            [ "$pid" = "$SOCAT_PID" ] && continue
            case "$(ps -p "$pid" -o comm= 2>/dev/null)" in
                *martypc* | *socat*) continue ;;
            esac
            intruders="$intruders $pid"
        done
        if [ -n "$intruders" ] && [ "$intruders" != "$warned" ]; then
            echo "warning:${intruders} has ${GUEST_PORT} open - that is the GUEST end." >&2
            echo "         Attach to ${HOST_PORT} instead; the guest end steals the" >&2
            echo "         emulator's input and shows you none of its output." >&2
        fi
        warned="$intruders"
    done
}
watch_guest_end &
WATCH_PID=$!
trap 'kill $SOCAT_PID $WATCH_PID 2>/dev/null' EXIT INT TERM

cat <<EOF
Link verified: a test byte made it from ${GUEST_PORT} to ${HOST_PORT}.

    ${HOST_PORT}            <- YOURS. Read and write this one.
    ${GUEST_PORT}   <- MartyPC's. Leave it alone.

MartyPC is already pointed at its end by install/martypc.toml:

    [[emulator.serial_bridge.connection]]
    guest_port = 0
    host_port_name = "${GUEST_PORT}"

    [[emulator.serial_bridge.port]]
    host_port_name = "${GUEST_PORT}"
    baud_rate = 0
    stop_bits = 1
    data_bits = 8
    parity = "None"
    flow_control = "None"

Talk to DOS from your side:

    # guest: COPY COM1 CON      (prints until it receives ^Z)
    printf 'Hello\\r\\n\\032' > ${HOST_PORT}

    # guest: COPY CON COM1      (type, then ^Z)
    cat -v ${HOST_PORT}

    screen ${HOST_PORT} 9600    # interactive, ctrl-a k to quit

Run only ONE of these at a time - they all read the same device, and two
readers split the bytes between them.

Press ctrl-c to tear down the link.

EOF

wait $SOCAT_PID
