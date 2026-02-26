#!/bin/sh

# === Configuration ===
IFACE="wl1-ap0"
KICK_RSSI=-75
RECOVER_RSSI=-60
FAIL_THRESHOLD=2

# Whitelist (space-separated MAC addresses)
WHITELIST="aa:00:11:bb:ff:33 88:cc:55:ff:dd:00"

# === Paths ===
PIDFILE="/var/run/rssi-kick.pid"
STATE_DIR="/tmp/rssi-kick"

# === Global variables ===
CLEANED=0
TOTAL_KICKED=0

# === PID protection ===
if [ -f "$PIDFILE" ]; then
    pid=$(cat "$PIDFILE")
    if kill -0 "$pid" 2>/dev/null; then
        logger -t rssi-kick "Already running (pid $pid), exiting"
        exit 1
    fi
fi

echo $$ > "$PIDFILE"
mkdir -p "$STATE_DIR"

# === Cleanup function ===
cleanup() {
    [ "$CLEANED" = 1 ] && return
    CLEANED=1

    logger -t rssi-kick "Stopping script..."

    # === Remove PID file ===
    rm -f "$PIDFILE"

    # === Kill background cleanup process if exists ===
    if [ -n "$CLEANUP_PID" ] && kill -0 "$CLEANUP_PID" 2>/dev/null; then
        kill "$CLEANUP_PID" 2>/dev/null
        logger -t rssi-kick "Cleanup process (pid $CLEANUP_PID) terminated"
    fi

    exit 0
}

# === Trap signals ===
trap cleanup INT TERM EXIT

# === Background cleanup process (removes old state files) ===
(
    while true; do
        sleep 3600  # 1 hour
        find "$STATE_DIR" -type f -mmin +60 -delete 2>/dev/null
        logger -t rssi-kick "Cleaned up old state files"
    done
) &

CLEANUP_PID=$!
logger -t rssi-kick "Cleanup process started (pid $CLEANUP_PID)"

# === Lowercase whitelist once ===
WHITELIST=$(echo "$WHITELIST" | tr 'A-Z' 'a-z')

logger -t rssi-kick "Started monitoring $IFACE (kick < ${KICK_RSSI}dBm, recover > ${RECOVER_RSSI}dBm)"

# === Main loop ===
while true; do
    
    # === Check if interface exists ===
    if ! iw dev "$IFACE" info >/dev/null 2>&1; then
        logger -t rssi-kick "Interface $IFACE not found, waiting 30s..."
        sleep 30
        continue
    fi

    # === Process station dump without subshell (heredoc trick) ===
    while read mac signal; do
	
	[ -z "$mac" ] && continue
	
	case "$signal" in
			# --- Skip if not number ---
            ''|*[!0-9-]*)
                logger -t rssi-kick "Warning: invalid signal '$signal' for $mac, skipping"
            continue
            ;;
	esac
	
	    # === Normalize MAC to lowercase ===
        mac=$(echo "$mac" | tr 'A-Z' 'a-z')

        # === Whitelist check (fast case statement) ===
        case " $WHITELIST " in
            *" $mac "*) continue ;;
        esac

        state_file="$STATE_DIR/$mac"

        # === read FAIL safely ===
        if [ -f "$state_file" ]; then
            FAIL=$(grep '^FAIL=' "$state_file" 2>/dev/null | cut -d= -f2)
            FAIL=${FAIL:-0}
        else
            FAIL=0
        fi
	
	    # === Convert to numbers for comparison ===
        signal_num=$((signal + 0))
        kick_num=$((KICK_RSSI + 0))
        recover_num=$((RECOVER_RSSI + 0))

        if [ "$signal_num" -lt "$kick_num" ]; then
            FAIL=$((FAIL + 1))

            if [ "$FAIL" -ge "$FAIL_THRESHOLD" ]; then
                TOTAL_KICKED=$((TOTAL_KICKED + 1))

                logger -t rssi-kick \
                  "Deauth $mac (${signal_num} dBm) [fail=$FAIL total=$TOTAL_KICKED]"

                ubus call hostapd.$IFACE del_client \
                  "{\"addr\":\"$mac\",\"reason\":5,\"deauth\":true}" \
                  >/dev/null 2>&1

                FAIL=0
            fi

        elif [ "$signal_num" -gt "$recover_num" ]; then
            # === Hysteresis recovery ===
            FAIL=0
        fi

        echo "FAIL=$FAIL" > "$state_file.tmp" && mv "$state_file.tmp" "$state_file"

    done <<EOF
$(iw dev "$IFACE" station dump | awk '
    /^Station/ {mac=$2}
    /^[[:space:]]*signal:/ {
        split($2, a, /[^0-9-]/)
        if (a[1] != "") print mac, a[1]
    }
')
EOF

    sleep 5

done
