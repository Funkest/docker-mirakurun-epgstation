#!/usr/bin/env bash

set -uo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CHANNEL="${1:-25}"
DURATION="${2:-15}"
TIMESTAMP="$(date '+%Y%m%d-%H%M%S')"

HOST_OUTPUT_DIR="$REPO_DIR/mirakurun/data/tuner-health/$TIMESTAMP"
CONTAINER_OUTPUT_DIR="/app-data/tuner-health/$TIMESTAMP"

CHANNELS_FILE="./config/dvbconf-for-isdb/conf/dvbv5_channels_isdbt.conf"
START_TIME="$(date --iso-8601=seconds)"

mkdir -p "$HOST_OUTPUT_DIR"

cd "$REPO_DIR" || exit 1

if ! [[ "$CHANNEL" =~ ^[0-9]+$ ]]; then
    echo "ERROR: channel must be numeric: $CHANNEL" >&2
    exit 2
fi

if ! [[ "$DURATION" =~ ^[0-9]+$ ]] || (( DURATION < 5 )); then
    echo "ERROR: duration must be an integer of at least 5 seconds: $DURATION" >&2
    exit 2
fi

if ! command -v docker >/dev/null 2>&1; then
    echo "ERROR: docker was not found." >&2
    exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "ERROR: python3 was not found." >&2
    exit 2
fi

mapfile -t ADAPTERS < <(
    find /dev/dvb -maxdepth 1 -type d -name 'adapter*' -printf '%f\n' 2>/dev/null |
    sed 's/^adapter//' |
    sort -n
)

if (( ${#ADAPTERS[@]} == 0 )); then
    echo "ERROR: no DVB adapters were found under /dev/dvb." >&2
    exit 3
fi

mapfile -t RUNNING_SERVICES < <(
    docker compose ps --status running --services 2>/dev/null
)

was_running()
{
    local service="$1"
    printf '%s\n' "${RUNNING_SERVICES[@]}" | grep -Fxq "$service"
}

restore_services()
{
    local services=()

    if was_running mirakurun; then
        services+=(mirakurun)
    fi

    if was_running epgstation; then
        services+=(epgstation)
    fi

    if (( ${#services[@]} > 0 )); then
        echo
        echo "=== restoring services ==="
        docker compose up -d "${services[@]}"
    fi
}

trap restore_services EXIT INT TERM

echo "=== tuner health check ==="
printf 'channel=%s\n' "$CHANNEL"
printf 'duration=%ss\n' "$DURATION"
printf 'adapters=%s\n' "${ADAPTERS[*]}"
printf 'output=%s\n' "$HOST_OUTPUT_DIR"
echo

docker compose stop epgstation mirakurun >/dev/null

OVERALL_STATUS=0
WARN_RF_ADAPTERS=()
SUMMARY_FILE="$HOST_OUTPUT_DIR/summary.txt"

{
    printf 'timestamp=%s\n' "$TIMESTAMP"
    printf 'channel=%s\n' "$CHANNEL"
    printf 'duration=%s\n' "$DURATION"
    printf 'adapters=%s\n\n' "${ADAPTERS[*]}"
} > "$SUMMARY_FILE"

for ADAPTER in "${ADAPTERS[@]}"; do
    TS_NAME="adapter${ADAPTER}-channel${CHANNEL}.ts"
    LOG_NAME="adapter${ADAPTER}-channel${CHANNEL}.log"

    HOST_TS="$HOST_OUTPUT_DIR/$TS_NAME"
    HOST_LOG="$HOST_OUTPUT_DIR/$LOG_NAME"

    CONTAINER_TS="$CONTAINER_OUTPUT_DIR/$TS_NAME"

    echo "=== adapter${ADAPTER}: capture ==="

    docker compose run -T --rm --no-deps \
        --entrypoint sh \
        mirakurun -lc "
            mkdir -p '$CONTAINER_OUTPUT_DIR'
            rm -f '$CONTAINER_TS'

            dvbv5-zap \
                -a '$ADAPTER' \
                -c '$CHANNELS_FILE' \
                -r \
                -P \
                -t '$DURATION' \
                -o '$CONTAINER_TS' \
                '$CHANNEL'
        " >"$HOST_LOG" 2>&1

    CAPTURE_STATUS=$?

    printf 'capture_status=%s\n' "$CAPTURE_STATUS"
    grep -E 'Signal=|Quality=|received [0-9]+ bytes|ERROR|failed|No such' \
        "$HOST_LOG" |
        tail -n 20 ||
        true

    if (( CAPTURE_STATUS != 0 )) || [[ ! -s "$HOST_TS" ]]; then
        echo "RESULT=FAIL: capture failed"
        {
            printf '=== adapter%s ===\n' "$ADAPTER"
            printf 'capture_status=%s\n' "$CAPTURE_STATUS"
            printf 'result=FAIL_CAPTURE\n\n'
        } >> "$SUMMARY_FILE"

        OVERALL_STATUS=1
        echo
        continue
    fi

    echo "=== adapter${ADAPTER}: TS integrity ==="

    ANALYSIS="$(
        python3 - "$HOST_TS" <<'PY'
import sys
from collections import Counter
from pathlib import Path

path = Path(sys.argv[1])
data = path.read_bytes()

packet_size = 188
packet_count = len(data) // packet_size

sync_errors = 0
tei_packets = 0
duplicate_packets = 0
continuity_errors = 0
invalid_afc = 0

last_packet_by_pid = {}
errors_by_pid = Counter()

for index in range(packet_count):
    packet = data[index * packet_size:(index + 1) * packet_size]

    if len(packet) != packet_size or packet[0] != 0x47:
        sync_errors += 1
        continue

    pid = ((packet[1] & 0x1F) << 8) | packet[2]
    tei = bool(packet[1] & 0x80)
    afc = (packet[3] >> 4) & 0x03
    cc = packet[3] & 0x0F

    if tei:
        tei_packets += 1

    if afc == 0:
        invalid_afc += 1
        errors_by_pid[pid] += 1
        continue

    has_adaptation = afc in (2, 3)
    has_payload = afc in (1, 3)
    discontinuity = False

    if has_adaptation:
        adaptation_length = packet[4]

        if adaptation_length > 0 and 5 + adaptation_length <= packet_size:
            discontinuity = bool(packet[5] & 0x80)

    if discontinuity:
        last_packet_by_pid.pop(pid, None)

    if not has_payload or pid == 0x1FFF:
        continue

    previous = last_packet_by_pid.get(pid)

    if previous is not None:
        previous_cc, previous_packet = previous

        if cc == previous_cc and packet == previous_packet:
            duplicate_packets += 1
            continue

        expected_cc = (previous_cc + 1) & 0x0F

        if cc != expected_cc:
            continuity_errors += 1
            errors_by_pid[pid] += 1

    last_packet_by_pid[pid] = (cc, packet)

print(f"file_bytes={len(data)}")
print(f"packets={packet_count}")
print(f"trailing_bytes={len(data) % packet_size}")
print(f"sync_errors={sync_errors}")
print(f"tei_packets={tei_packets}")
print(f"invalid_afc={invalid_afc}")
print(f"duplicate_packets={duplicate_packets}")
print(f"continuity_errors={continuity_errors}")

if errors_by_pid:
    print(
        "top_error_pids=" +
        ",".join(
            f"0x{pid:04x}:{count}"
            for pid, count in errors_by_pid.most_common(10)
        )
    )
else:
    print("top_error_pids=")
PY
    )"

    printf '%s\n' "$ANALYSIS"

    SYNC_ERRORS="$(
        sed -n 's/^sync_errors=//p' <<<"$ANALYSIS"
    )"
    TEI_PACKETS="$(
        sed -n 's/^tei_packets=//p' <<<"$ANALYSIS"
    )"
    INVALID_AFC="$(
        sed -n 's/^invalid_afc=//p' <<<"$ANALYSIS"
    )"
    CONTINUITY_ERRORS="$(
        sed -n 's/^continuity_errors=//p' <<<"$ANALYSIS"
    )"

    RESULT="PASS"

    if (( SYNC_ERRORS > 0 ||
          TEI_PACKETS > 0 ||
          INVALID_AFC > 0 ||
          CONTINUITY_ERRORS > 0 )); then
        RESULT="FAIL_TS"
        OVERALL_STATUS=1
    elif grep -Eq 'Quality= Poor|PER=[1-9]|postBER=[1-9]' "$HOST_LOG"; then
        RESULT="WARN_RF"
        WARN_RF_ADAPTERS+=("$ADAPTER")
    fi

    printf 'RESULT=%s\n' "$RESULT"

    {
        printf '=== adapter%s ===\n' "$ADAPTER"
        printf 'capture_status=%s\n' "$CAPTURE_STATUS"
        printf '%s\n' "$ANALYSIS"
        printf 'result=%s\n\n' "$RESULT"
    } >> "$SUMMARY_FILE"

    echo
done

echo "=== USB/kernel errors during test ==="

KERNEL_ERRORS="$(
    sudo journalctl -k \
        --since "$START_TIME" \
        --no-pager 2>/dev/null |
    grep -Ei \
        'smsusb.*error|urb status|usb .*disconnect|usb .*reset|device descriptor read|I/O error|uas.*error|sda.*error' ||
    true
)"

if [[ -n "$KERNEL_ERRORS" ]]; then
    printf '%s\n' "$KERNEL_ERRORS"
    printf '\n=== kernel errors ===\n%s\n' "$KERNEL_ERRORS" >> "$SUMMARY_FILE"
    OVERALL_STATUS=1
else
    echo "none"
    printf '\n=== kernel errors ===\nnone\n' >> "$SUMMARY_FILE"
fi

echo
echo "=== final result ==="

if (( OVERALL_STATUS != 0 )); then
    echo "FAIL"
    printf '\nfinal_result=FAIL\n' >> "$SUMMARY_FILE"
elif (( ${#WARN_RF_ADAPTERS[@]} > 0 )); then
    echo "WARN_RF (adapters: ${WARN_RF_ADAPTERS[*]})"
    printf '\nfinal_result=WARN_RF adapters=%s\n' "${WARN_RF_ADAPTERS[*]}" >> "$SUMMARY_FILE"
else
    echo "PASS"
    printf '\nfinal_result=PASS\n' >> "$SUMMARY_FILE"
fi

printf 'summary=%s\n' "$SUMMARY_FILE"

exit "$OVERALL_STATUS"
