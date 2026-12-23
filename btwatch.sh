#!/bin/bash
# btwatch — poll the Bluetooth link of a keyboard and log every change.
#
# Run this in a second terminal while you use the keyboard, and leave it running
# overnight to measure idle battery drain. Ctrl-C prints a summary.
#
#   ./btwatch.sh                 watch every connected HID device
#   ./btwatch.sh "Keychron K2"   watch one device by name (substring, case-insensitive)
#   ./btwatch.sh -i 10 "K2"      poll every 10 seconds (default 5)
#
# Written for the stock macOS bash 3.2, so state lives in files rather than maps.

set -uo pipefail
cd "$(dirname "$0")"

INTERVAL=5
while getopts "i:" opt; do
    case "$opt" in
        i) INTERVAL="$OPTARG" ;;
        *) echo "usage: $0 [-i seconds] [name-filter]" >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
FILTER="${1:-}"

mkdir -p reports
LOG="reports/btwatch-$(date +%Y%m%d-%H%M%S).log"
STATE=$(mktemp -d /tmp/btwatch.XXXXXX)
COUNTERS="$STATE/counters"
printf 'disconnects=0\nsamples=0\nconnected=0\n' > "$COUNTERS"

slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }

get() { cat "$STATE/$1" 2>/dev/null; }
put() { printf '%s' "$2" > "$STATE/$1"; }

counter() { grep "^$1=" "$COUNTERS" | cut -d= -f2; }
bump() {
    local v
    v=$(( $(counter "$1") + ${2:-1} ))
    sed -i '' "s/^$1=.*/$1=$v/" "$COUNTERS"
}

# Battery comes from the HID service; it updates faster than system_profiler.
battery_snapshot() {
    ioreg -r -k BatteryPercent -a 2>/dev/null \
        | plutil -convert json -o - - 2>/dev/null \
        | jq -r '.[]? | [(.Product // "?"), (.BatteryPercent | tostring),
                         (.Transport // "-")] | @tsv' 2>/dev/null
}

# Connection state, RSSI and firmware come from the Bluetooth stack.
link_snapshot() {
    system_profiler SPBluetoothDataType -json 2>/dev/null | jq -r '
        (.SPBluetoothDataType[0] // {}) as $r
        | ((($r.device_connected // []) | map(to_entries[] | {n: .key, s: "connected", v: .value}))
          + (($r.device_not_connected // []) | map(to_entries[] | {n: .key, s: "offline", v: .value})))
        | .[]
        | select(((.v.device_minorType // "") | test("Keyboard"; "i"))
                 or ((.v.device_services // "") | test("HID"; "i"))
                 or ((.v.device_batteryLevelMain // "") != ""))
        | [.n, .s, (.v.device_batteryLevelMain // "-"), (.v.device_rssi // "-"),
           (.v.device_firmwareVersion // "-"), (.v.device_address // "-")] | @tsv' 2>/dev/null
}

matches() { [ -z "$FILTER" ] || printf '%s' "$1" | grep -qi -- "$FILTER"; }

START_EPOCH=$(date +%s)
stamp() { date "+%Y-%m-%d %H:%M:%S"; }
emit() { printf '%s  %s\n' "$(stamp)" "$1" | tee -a "$LOG"; }

summary() {
    trap - INT TERM
    local now elapsed samples connected disconnects
    now=$(date +%s); elapsed=$((now - START_EPOCH))
    samples=$(counter samples); connected=$(counter connected); disconnects=$(counter disconnects)
    {
        echo
        echo "---------- btwatch summary ----------"
        printf 'watched for      %dh %dm %ds\n' $((elapsed / 3600)) $(((elapsed % 3600) / 60)) $((elapsed % 60))
        printf 'samples          %d (link up in %d)\n' "$samples" "$connected"
        [ "$samples" -gt 0 ] && printf 'link uptime      %d%%\n' $((connected * 100 / samples))
        printf 'disconnects      %d\n' "$disconnects"
        for f in "$STATE"/batt_first_*; do
            [ -e "$f" ] || continue
            local key dev b0 b1 t0 hrs drop
            key=${f##*/batt_first_}
            dev=$(get "name_$key"); b0=$(get "batt_first_$key"); b1=$(get "batt_last_$key")
            t0=$(get "batt_t_$key")
            [ -z "$b1" ] && continue
            hrs=$((now - t0)); drop=$((b0 - b1))
            printf 'battery %-24s %s%% -> %s%% (-%s%% over %dh %dm)\n' \
                "$dev" "$b0" "$b1" "$drop" $((hrs / 3600)) $(((hrs % 3600) / 60))
            [ "$hrs" -gt 1800 ] && printf '%-32s %s%%/hour\n' "" \
                "$(awk -v d="$drop" -v h="$hrs" 'BEGIN{printf "%.2f", d/(h/3600)}')"
        done
        echo "log: $LOG"
        echo
        echo "Reading the numbers:"
        echo "  link uptime under 100% with the keyboard in range -> flaky radio or dying cell"
        echo "  idle drain over ~0.5%/hour from a full charge     -> worn battery"
        echo "  RSSI worse than -75 dBm at 1 m                    -> weak antenna or shielding"
    } | tee -a "$LOG"
    rm -rf "$STATE"
    exit 0
}
trap summary INT TERM

emit "watching${FILTER:+ \"$FILTER\"} every ${INTERVAL}s — Ctrl-C for a summary. log: $LOG"

while true; do
    bump samples
    any_connected=0

    while IFS=$'\t' read -r name state batt rssi fw addr; do
        [ -z "${name:-}" ] && continue
        matches "$name" || continue
        key=$(slug "$name")
        put "name_$key" "$name"
        [ "$state" = "connected" ] && any_connected=1

        prev=$(get "state_$key")
        if [ "$prev" != "$state" ]; then
            if [ -n "$prev" ] && [ "$state" != "connected" ]; then
                bump disconnects
                emit "DISCONNECT  $name  (rssi $rssi)"
            elif [ -n "$prev" ]; then
                emit "RECONNECT   $name  (rssi $rssi, battery $batt)"
            else
                emit "seen        $name  state=$state battery=$batt rssi=$rssi fw=$fw addr=$addr"
            fi
            put "state_$key" "$state"
        fi
        last_rssi=$(get "rssi_$key")
        if [ "$rssi" != "-" ] && [ "$last_rssi" != "$rssi" ]; then
            put "rssi_$key" "$rssi"
            emit "rssi        $name  ${rssi} dBm"
        fi
    done < <(link_snapshot)

    while IFS=$'\t' read -r product pct transport; do
        [ -z "${product:-}" ] && continue
        matches "$product" || continue
        key=$(slug "$product")
        put "name_$key" "$product"
        if [ -z "$(get "batt_first_$key")" ]; then
            put "batt_first_$key" "$pct"
            put "batt_t_$key" "$(date +%s)"
            emit "battery     $product at ${pct}% ($transport)"
        elif [ "$(get "batt_last_$key")" != "$pct" ]; then
            emit "battery     $product $(get "batt_last_$key")% -> ${pct}%"
        fi
        put "batt_last_$key" "$pct"
        any_connected=1
    done < <(battery_snapshot)

    [ "$any_connected" -eq 1 ] && bump connected
    sleep "$INTERVAL"
done
