#!/usr/bin/env bash
# tuner-watch: detect kernel-level USB tuner failure (unrecoverable without power cycle) and SSD/storage
# errors, notify via ntfy, record evidence, and after a grace period prepare the system for a manual power
# cycle (tuner failure only). Runs every minute from tuner-watch.timer as root.
# SSD policy: the USB NVMe bridge sleeps after 5-10 min idle; we do NOT keep it awake. We only record
# per-minute I/O counters so a future failure can be correlated with idle time, and wake it once a day
# before the SMART read in the heartbeat.
# TS policy (2026-12-27): a tuner can stay "present" while silently dropping packets, so the recording being
# written is sampled every minute. the result is kept until a later recording proves clean.

set -u

CONF="${TUNER_WATCH_CONF:-/etc/tuner-watch.conf}"
# shellcheck disable=SC1090
. "$CONF"

: "${NTFY_URL:?NTFY_URL must be set in $CONF}"
: "${EXPECTED_TUNERS:=2}"
: "${HALT_ENABLED:=1}"
: "${HALT_AFTER_SEC:=600}"
: "${RENOTIFY_SEC:=600}"
: "${HEARTBEAT_HOUR:=9}"
: "${FLOOD_LINES_PER_MIN:=1000}"
: "${RECORDING_DIR:=/home/user/Videos}"
: "${COMPOSE_DIR:=/home/user/docker-mirakurun-epgstation}"
: "${DIAG_DIR:=/home/user/ssd-diagnostics}"
: "${SSD_DEV:=/dev/sda}"
: "${SSD_PART:=/dev/sda1}"
: "${SSD_SMART_TYPE:=sntjmicron}"
: "${SSD_USB_VENDOR:=152d}"

: "${D_SAMPLES:=3}"
: "${D_INTERVAL_SEC:=4}"
: "${TS_MAX_ERRORS:=20}"         # continuity errors per sample; a healthy recording has 0, the 2026-12-21 failure ~1300
: "${TS_SAMPLE_MB:=16}"
: "${TS_ACTIVE_SEC:=90}"         # a recording modified within this many seconds counts as being written
: "${TS_RENOTIFY_SEC:=21600}"    # re-send interval while packet loss is the only failure
: "${EPGSTATION_URL:=http://localhost:8888}"
: "${REC_STALL_SEC:=60}"         # a running recording is written several times a second
: "${STATE_DIR:=/var/lib/tuner-watch}"
: "${LOG:=/var/log/tuner-watch.log}"
STATE="$STATE_DIR/state"
IOLOG="$STATE_DIR/sda-stat.log"
TSSTATE="$STATE_DIR/ts-state"
HOST="$(hostname)"

mkdir -p "$STATE_DIR" "$DIAG_DIR"

log() { printf '%s %s\n' "$(date --iso-8601=seconds)" "$*" >> "$LOG"; }

# state file: simple key=value lines
state_get() { sed -n "s/^$1=//p" "$STATE" 2>/dev/null | head -n 1; }

prev_status="$(state_get status)"
first_fail="$(state_get first_fail)"
first_hard="$(state_get first_hard)"
last_notify="$(state_get last_notify)"
last_heartbeat="$(state_get last_heartbeat)"
prev_media_err="$(state_get smart_media_err)"
now="$(date +%s)"

save_state() {  # $1=status $2=first_fail $3=last_notify
    printf 'status=%s\nfirst_fail=%s\nfirst_hard=%s\nlast_notify=%s\nlast_heartbeat=%s\nsmart_media_err=%s\n' \
        "$1" "$2" "$first_hard" "$3" "$last_heartbeat" "$prev_media_err" > "$STATE"
}

# ---------- SSD I/O counter log (passive; lets a failure be correlated with idle time) ----------
sda_base="/sys/block/$(basename "$SSD_DEV")"
if read -r rd _ _ _ wr _ < "$sda_base/stat" 2>/dev/null; then
    printf '%s %s %s\n' "$now" "$rd" "$wr" >> "$IOLOG"
    if (( $(wc -l < "$IOLOG") > 25000 )); then  # ~14 days at one line per minute
        tail -n 20000 "$IOLOG" > "$IOLOG.tmp" && mv "$IOLOG.tmp" "$IOLOG"
    fi
fi

# timestamp of the last minute in which the I/O counters changed
last_io_ts() {
    awk 'NR==1{pr=$2;pw=$3;t=$1;next} {if($2!=pr||$3!=pw){t=$1;pr=$2;pw=$3}} END{print t}' "$IOLOG" 2>/dev/null
}

# ---------- notify ----------
# $1=title (ASCII) $2=priority(1-5) $3=tags $4=body ; retries so a transient network error does not lose an alert
notify() {
    local title="$1" prio="$2" tags="$3" body="$4" i
    for i in 1 2 3; do
        if curl -fsS -m 20 \
            -H "Title: [$HOST] $title" \
            -H "Priority: $prio" \
            -H "Tags: $tags" \
            --data-binary "$body" \
            "$NTFY_URL" >/dev/null 2>&1; then
            log "notified: $title"
            return 0
        fi
        sleep 5
    done
    log "NOTIFY FAILED: $title"
    return 1
}

# ---------- checks ----------
hard=()   # unrecoverable without power cycle -> halt path
soft=()   # notify + evidence only

# (A) usb hub worker / (D) tuner reader or zap process in uninterruptible sleep: the signature of the dvb_core
# disconnect deadlock. a D state is normal for tens of ms while dvbv5-zap opens/tunes the frontend (USB control
# transfer wait; 2026-10-20 false alerts at EPG gathering), so the same pid must stay in D across D_SAMPLES
# samples D_INTERVAL_SEC apart; the real deadlock lasted >40 min
# match args, not comm: ps cuts comm to 15 chars ("kworker/0:2+usb"), which hid the hub deadlock on 2026-10-30, 12-21 and 12-27
d_pids() {  # "pid kind" per line, sorted, for the processes we care about
    ps -eo pid=,stat=,args= | awk '$2 ~ /^D/ {
        if ($3 ~ /^\[kworker.*usb_hub_wq/) print $1, "usb_hub_wq"
        else if ($3 ~ /(^|\/)dvbv5-zap$/) print $1, "dvbv5-zap"
        else if ($3 ~ /(^|\/)perl$/ && $4 ~ /read-dvr\.pl$/) print $1, "read-dvr"  # reader of our Mirakurun fork
        else if ($3 ~ /(^|\/)perl$/ && $4 ~ /tune-dvb\.pl$/) print $1, "tune-dvb"  # the same, tuning and reading in one
        else if ($3 ~ /(^|\/)cat$/ && $4 ~ /^\/dev\/dvb\//) print $1, "cat-dvb" }' | sort
}
if [[ -n "${TUNER_WATCH_TEST_DPIDS_FILE:-}" ]]; then  # test hook: fake the sample from a file
    d_pids() { sort "$TUNER_WATCH_TEST_DPIDS_FILE" 2>/dev/null; }
fi
d_first="$(d_pids)"
d_stuck="$d_first"
if [[ -n "$d_stuck" ]]; then
    d_detail="$(ps -o pid=,stat=,wchan:24=,args= -p "$(awk '{print $1}' <<<"$d_stuck" | paste -sd,)" 2>/dev/null | cut -c1-120 | tr '\n' ';')"
    for ((i = 1; i < D_SAMPLES; i++)); do
        sleep "$D_INTERVAL_SEC"
        d_stuck="$(comm -12 <(printf '%s\n' "$d_stuck") <(d_pids))"
        [[ -z "$d_stuck" ]] && break
    done
fi
if [[ -z "$d_stuck" && -n "$d_first" ]]; then
    log "transient D state ignored (gone within $(( (D_SAMPLES - 1) * D_INTERVAL_SEC ))s): $d_detail"
elif [[ -n "$d_stuck" ]]; then
    grep -q usb_hub_wq <<<"$d_stuck" && hard+=("(A) usb_hub_wq kernel thread in D state for >=$(( (D_SAMPLES - 1) * D_INTERVAL_SEC ))s")
    grep -qv usb_hub_wq <<<"$d_stuck" && hard+=("(D) tuner reader process in D state for >=$(( (D_SAMPLES - 1) * D_INTERVAL_SEC ))s: $(grep -v usb_hub_wq <<<"$d_stuck" | tr '\n' ';')")
fi

# (B) missing frontends
n_fe="$(ls /dev/dvb/adapter*/frontend0 2>/dev/null | wc -l)"
if (( n_fe < EXPECTED_TUNERS )); then
    soft+=("(B) frontend0 count=$n_fe expected=$EXPECTED_TUNERS")
fi

# (I) the host has the tuners, but the Mirakurun container does not. when all tuners are unplugged at once, /dev/dvb is
# removed and made anew, and the bind mount keeps showing the removed one until the container is restarted
# (2027-01-01: RECOVERED was sent although no recording could have started)
# while Mirakurun is stopped there is nothing to compare
if [[ -n "${TUNER_WATCH_TEST_MIRAKURUN_ROOT:-}" ]]; then  # test hook: a directory instead of the container's root
    mirakurun_root="$TUNER_WATCH_TEST_MIRAKURUN_ROOT"
else
    mirakurun_pid="$(pgrep -o -f '^Mirakurun: Server')"
    mirakurun_root="${mirakurun_pid:+/proc/$mirakurun_pid/root}"
fi
if [[ -n "$mirakurun_root" && -d "$mirakurun_root/" ]]; then
    unseen=""
    for f in /dev/dvb/adapter*/frontend0; do
        [[ -e "$f" ]] || continue
        # the numbers as well: a node left over from before points to a device which is gone
        [[ "$(stat -c %t:%T "$f" 2>/dev/null)" == "$(stat -c %t:%T "$mirakurun_root$f" 2>/dev/null)" ]] || unseen+=" $(basename "$(dirname "$f")")"
    done
    [[ -n "$unseen" ]] && soft+=("(I) the Mirakurun container does not see:$unseen. recordings will fail until it is restarted (when nothing is recording): cd $COMPOSE_DIR && docker compose restart mirakurun")
fi

# (C) kernel log flood
klog_1min="$(journalctl -k --since -1min --no-pager 2>/dev/null)"
k_lines="$(printf '%s' "$klog_1min" | grep -c '')"
if (( k_lines > FLOOD_LINES_PER_MIN )); then
    soft+=("(C) kernel log flood: $k_lines lines/min")
fi

# (E) recording storage read-only or unmounted
rec_opts="$(findmnt -no OPTIONS "$RECORDING_DIR" 2>/dev/null || true)"
if [[ -z "$rec_opts" ]]; then
    soft+=("(E) recording dir not mounted: $RECORDING_DIR")
elif grep -qE '(^|,)ro(,|$)' <<<"$rec_opts"; then
    soft+=("(E) recording dir mounted read-only: $RECORDING_DIR")
fi

# (F) SSD / storage errors in the kernel log: the first sign of the July-type bridge failure
sda_name="$(basename "$SSD_DEV")"
sda_err="$(printf '%s' "$klog_1min" | grep -cE "I/O error, dev $sda_name|EXT4-fs (error|warning) \(device $sda_name|Sense Key|UNKNOWN\(0x2003\)|\[$sda_name\].*(Result|timing out|abort)|uas.*(error|reset)|Buffer I/O error on dev $sda_name")"
if (( sda_err > 0 )); then
    soft+=("(F) SSD/kernel storage errors: $sda_err lines/min")
fi

# (G) packet loss / undecoded packets in the recording being written. USB and signal can look healthy while the
# tuner itself drops packets (2026-12-21..27: 16 recordings lost, no alert)
ts_probe() {  # $1=file -> "packets cc_errors scrambled", read from the tail of the file
    timeout 30 python3 -I - "$1" "$TS_SAMPLE_MB" <<'PY'
import os, sys
path, mb = sys.argv[1], int(sys.argv[2])
size, want = os.path.getsize(path), mb * 1000000 // 188 * 188
with open(path, 'rb') as f:
    f.seek(max(0, size - want) // 188 * 188)
    b = f.read(want)
start = next((s for s in range(188) if b[s:s + 940:188] == b'\x47' * 5), None)
if start is None:
    sys.exit(1)
last, total, err, scr = {}, 0, 0, 0
for i in range(start, len(b) - 187, 188):
    if b[i] != 0x47:
        err += 1
        continue
    total += 1
    h1, h3 = b[i + 1], b[i + 3]
    pid = (h1 & 0x1f) << 8 | b[i + 2]
    if h3 >> 6:
        scr += 1
    if pid == 0x1fff or not h3 & 0x10:
        continue
    cc = h3 & 0x0f
    announced = h3 & 0x20 and b[i + 4] and b[i + 5] & 0x80  # discontinuity_indicator: a legal jump
    if pid in last and not announced and cc not in (last[pid], (last[pid] + 1) & 0x0f):
        err += 1
    last[pid] = cc
print(total, err, scr)
PY
}
ts_get() { sed -n "s/^$1=//p" "$TSSTATE" 2>/dev/null | head -n 1; }
ts_streak="$(ts_get streak)"; ts_streak="${ts_streak:-0}"
ts_bad="$(ts_get bad)"; ts_last="$(ts_get last)"
ts_seen=0; ts_worst=""
while IFS= read -r -d '' f; do
    (( $(stat -c %s "$f" 2>/dev/null || echo 0) > 2 * TS_SAMPLE_MB * 1000000 )) || continue  # skip the tune-in part
    read -r ts_n ts_e ts_s < <(ts_probe "$f") || continue
    [[ -n "${ts_s:-}" ]] || continue
    ts_seen=1
    ts_last="$(date '+%F %T') $(basename "$f" | cut -b1-70 | iconv -c -f UTF-8 -t UTF-8 2>/dev/null): packets=$ts_n cc_errors=$ts_e scrambled=$ts_s"
    (( ts_e >= TS_MAX_ERRORS || ts_s * 100 >= ts_n )) && ts_worst="$ts_last"
done < <(find "$RECORDING_DIR" -maxdepth 1 -type f -name '*.m2ts' -newermt "-$TS_ACTIVE_SEC seconds" -print0 2>/dev/null)
if (( ts_seen )); then
    if [[ -n "$ts_worst" ]]; then
        ts_streak=$((ts_streak + 1))
        (( ts_streak >= 2 )) && ts_bad="$ts_worst"  # two samples in a row, so one burst of interference does not alert
    else
        ts_streak=0; ts_bad=""
    fi
    printf 'streak=%s\nbad=%s\nlast=%s\n' "$ts_streak" "$ts_bad" "$ts_last" > "$TSSTATE"
fi

# (H) EPGStation is recording but the file stopped growing: the rest of the program is being lost while the tuner
# and the part written so far look healthy (2026-12-28: both readers in Mirakurun had ended, no alert)
rec_stalled="$(timeout 20 python3 -I - "$EPGSTATION_URL" "$RECORDING_DIR" "$REC_STALL_SEC" <<'PY'
import json, os, sys, time, urllib.request
url, base, limit = sys.argv[1], sys.argv[2], int(sys.argv[3])
try:
    records = json.load(urllib.request.urlopen(url + '/api/recording?isHalfWidth=true&limit=20', timeout=10))['records']
except Exception:
    sys.exit()  # EPGStation is stopped or restarting
now, stalled = time.time(), []
for r in records:
    if now > r['endAt'] / 1000 + 120:
        continue  # left over from a crash
    for v in r.get('videoFiles') or [{'filename': ''}]:
        try:
            written = os.path.getmtime(os.path.join(base, v['filename'])) if v['filename'] else 0
        except OSError:
            written = 0
        idle = now - max(written, r['startAt'] / 1000)
        if idle > limit:
            stalled.append('%s: nothing written for %d s' % (v['filename'][:50] or 'id %s' % r['id'], idle))
print('; '.join(stalled))
PY
)"
[[ -n "$rec_stalled" ]] && soft+=("(H) recording stalled: $rec_stalled")
other_soft=${#soft[@]}
[[ -n "$ts_bad" ]] && soft+=("(G) damaged recording: $ts_bad")

reasons=("${hard[@]}" "${soft[@]}")
status=ok
(( ${#reasons[@]} > 0 )) && status=fail

evidence() {
    local lio; lio="$(last_io_ts)"
    printf 'reasons:\n'
    printf -- '- %s\n' "${reasons[@]}"
    printf '\nlast TS sample: %s\n' "${ts_last:-none}"
    printf '/dev/dvb: %s\n' "$(ls /dev/dvb 2>&1 | tr '\n' ' ')"
    printf 'frontend0: %s\n' "$(ls /dev/dvb/adapter*/frontend0 2>/dev/null | tr '\n' ' ')"
    printf 'in the Mirakurun container: %s\n' "$( [[ -n "$mirakurun_root" ]] && ls "$mirakurun_root"/dev/dvb 2>&1 | tr '\n' ' ' || echo 'not running')"
    printf 'D-state: %s\n' "$(ps -eo pid=,stat=,args= | awk '$2 ~ /^D/' | cut -c1-80 | tr '\n' ';')"
    printf 'SSD last I/O: %s (idle %s min)\n' "$( [[ -n $lio ]] && date -d @"$lio" '+%F %T' )" "$( [[ -n $lio ]] && echo $(( (now - lio) / 60 )) )"
    printf 'journal: %s\n' "$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[KMG]')"
    printf 'kernel (non-flood, last 2min):\n%s\n' \
        "$(journalctl -k --since -2min --no-pager -o short 2>/dev/null | grep -vE 'urb status -71|kmsg buffer overrun' | tail -n 8)"
}

# ---------- diagnostics dump (on first detection and before halting, so evidence survives) ----------
dump_diag() {
    local f="$DIAG_DIR/tuner-watch-failure-$(date +%Y%m%d-%H%M%S).log" lio usbdev
    lio="$(last_io_ts)"
    {
        echo "=== tuner-watch failure dump $(date --iso-8601=seconds) ==="
        evidence
        echo; echo "=== SSD: bridge / scsi state ==="
        for d in /sys/bus/usb/devices/*; do
            [[ -f "$d/idVendor" && "$(timeout 2 cat "$d/idVendor" 2>/dev/null)" == "$SSD_USB_VENDOR" ]] || continue
            usbdev="$(basename "$d")"
            printf 'usb %s: speed=%s runtime=%s devnum=%s\n' "$usbdev" "$(timeout 2 cat "$d/speed" 2>&1)" "$(timeout 2 cat "$d/power/runtime_status" 2>&1)" "$(timeout 2 cat "$d/devnum" 2>&1)"
        done
        [[ -z "${usbdev:-}" ]] && echo "usb bridge (vendor $SSD_USB_VENDOR) NOT present on the bus"
        printf 'scsi state=%s\n' "$(timeout 2 cat "$sda_base/device/state" 2>&1)"
        printf 'last I/O: %s (idle %s min)\n' "$( [[ -n $lio ]] && date -d @"$lio" '+%F %T' )" "$( [[ -n $lio ]] && echo $(( (now - lio) / 60 )) )"
        echo "--- passthrough probe (smartctl) ---"
        timeout 30 smartctl -H -d "$SSD_SMART_TYPE" "$SSD_DEV" 2>&1 | tail -n 3
        echo "--- normal read probe (4 KiB direct) ---"
        t0=$(date +%s.%N)
        timeout 30 dd if="$SSD_PART" of=/dev/null bs=4k count=1 iflag=direct 2>&1 | tail -n 1
        echo "read probe status=${PIPESTATUS[0]} elapsed=$(echo "$(date +%s.%N) - $t0" | bc)s"
        echo "--- I/O counter log tail ---"
        tail -n 15 "$IOLOG" | while read -r t r w; do printf '%s r=%s w=%s\n' "$(date -d @"$t" '+%T')" "$r" "$w"; done
        echo; echo "=== D-state stacks ==="
        for p in $(ps -eo pid=,stat= | awk '$2 ~ /^D/ {print $1}'); do
            echo "--- pid $p $(cat /proc/$p/comm 2>/dev/null) ---"; timeout 3 cat /proc/$p/stack 2>&1
        done
        echo; echo "=== dvb fd holders ==="
        for p in /proc/[0-9]*; do for fd in "$p"/fd/*; do
            l="$(readlink "$fd" 2>/dev/null)"; [[ "$l" == *dvb* ]] && echo "$(basename "$p") $(cat "$p/comm" 2>/dev/null) $(cut -d' ' -f3 "$p/stat" 2>/dev/null) $l"
        done; done 2>/dev/null
        echo; echo "=== usb sysfs ==="
        for d in /sys/bus/usb/devices/*; do [[ -f "$d/idVendor" ]] && printf '%s %s:%s %s\n' "$(basename "$d")" "$(timeout 2 cat "$d/idVendor")" "$(timeout 2 cat "$d/idProduct")" "$(timeout 2 cat "$d/product" 2>/dev/null)"; done
        echo; echo "=== kernel log tail (non-flood) ==="
        journalctl -k --since -30min --no-pager -o short-iso 2>/dev/null | grep -vE 'urb status -71|kmsg buffer overrun' | tail -n 100
    } > "$f" 2>&1
    sync
    log "diagnostics dumped: $f"
}

# ---------- safe halt: make filesystems safe for a manual power cut, then stop CPU ----------
safe_halt() {
    log "safe_halt: begin"
    # stop db/app first so mariadb flushes; mirakurun may hang on D-state children, so bounded
    timeout 90 docker compose -f "$COMPOSE_DIR/docker-compose.yml" stop epgstation mysql >/dev/null 2>&1
    timeout 30 docker compose -f "$COMPOSE_DIR/docker-compose.yml" stop mirakurun  >/dev/null 2>&1
    log "safe_halt: containers stopped (bounded); syncing and remounting read-only"
    sync
    echo s > /proc/sysrq-trigger; sleep 3
    echo u > /proc/sysrq-trigger; sleep 5
    # nothing below can be logged any more (root is read-only)
    echo o > /proc/sysrq-trigger
}

# ---------- SMART (daily, in the heartbeat): wake the bridge with a normal read, then read via passthrough ----------
smart_summary() {
    timeout 20 dd if="$SSD_PART" of=/dev/null bs=1M count=1 iflag=direct >/dev/null 2>&1
    local out health cw temp media errlog
    out="$(timeout 60 smartctl -H -A -d "$SSD_SMART_TYPE" "$SSD_DEV" 2>&1)"
    health="$(grep -oE 'self-assessment test result: [A-Za-z]+' <<<"$out" | awk '{print $NF}')"
    cw="$(awk '/^Critical Warning:/{print $NF}' <<<"$out")"
    temp="$(awk '/^Temperature:/{print $2}' <<<"$out")"
    media="$(awk '/^Media and Data Integrity Errors:/{gsub(",","",$NF); print $NF}' <<<"$out")"
    errlog="$(awk '/^Error Information Log Entries:/{gsub(",","",$NF); print $NF}' <<<"$out")"
    printf 'health=%s critical_warning=%s temp=%sC media_err=%s errlog=%s' \
        "${health:-UNKNOWN}" "${cw:-?}" "${temp:-?}" "${media:-?}" "${errlog:-?}"
}

# ---------- state machine ----------
# the hub keeps powering the tuners while the Pi is off, so they must be replugged to lose a bad state (2026-12-27)
RECOVER_STEPS="TO RECOVER: (1) cut Pi USB-C power, hub AC and the hub upstream cable. (2) While the Pi is off, unplug BOTH tuners from the hub, wait 10s, replug. (3) Restore hub AC, then Pi power; connect the upstream cable once the green LED blinks. Never unplug a tuner while Mirakurun is running."
if [[ "$status" == fail ]]; then
    kind=soft; prio=4; tags="warning,tv"
    [[ -n "$rec_stalled" ]] && prio=5
    renotify="$RENOTIFY_SEC"
    (( ${#hard[@]} == 0 && other_soft == 0 )) && renotify="$TS_RENOTIFY_SEC"
    became_hard=0
    if (( ${#hard[@]} > 0 )); then
        kind=hard; prio=5; tags="rotating_light,tv"
        # the halt countdown starts at the hard failure, not at an earlier notify-only one
        [[ -z "$first_hard" ]] && { first_hard="$now"; became_hard=1; }
    else
        first_hard=""
    fi

    if [[ "$prev_status" != fail || "$became_hard" == 1 ]]; then
        [[ "$prev_status" != fail || -z "$first_fail" ]] && first_fail="$now"
        notify "ALERT: failure detected ($kind)" "$prio" "$tags" \
"Failure detected on $HOST at $(date '+%F %T').
$( [[ $kind == hard ]] && echo "This is NOT recoverable without a manual power cycle. After ${HALT_AFTER_SEC}s without recovery the Pi will stop containers, sync, remount read-only and halt. $RECOVER_STEPS" || echo "Notify-only condition. Evidence is being saved under $DIAG_DIR/. Check the Pi; no automatic recovery." )
$( [[ -n "$ts_bad" ]] && echo "Packet loss: recordings are being damaged now. A Pi restart alone does not clear it. $RECOVER_STEPS" )
$( [[ -n "$rec_stalled" ]] && echo "The recording is being lost now. Stop it in EPGStation (this releases the tuner), then reserve the rest of the program again. If the tuner stays unavailable, restart the mirakurun container." )

$(evidence)"
        last_notify="$now"
        dump_diag
    elif (( now - ${last_notify:-0} >= renotify )); then
        notify "STILL FAILING ($kind)" "$prio" "$tags" \
"Failure persists since $(date -d @"${first_fail:-$now}" '+%F %T') ($(( (now - ${first_fail:-$now}) / 60 )) min).

$(evidence)"
        last_notify="$now"
    fi

    # write state before any halt path so it survives
    save_state fail "$first_fail" "$last_notify"

    if [[ "$kind" == hard && "$HALT_ENABLED" == 1 ]] && (( now - ${first_hard:-$now} >= HALT_AFTER_SEC )); then
        dump_diag
        # halt only when the halt notice was actually delivered; otherwise retry next minute
        if notify "HALTING NOW: manual power cycle required" 5 "rotating_light,electric_plug" \
"$HOST is halting now ($(date '+%F %T')) because the tuner failure persisted for $(( (now - first_hard) / 60 )) min.
Filesystems are synced and read-only; it is safe to cut power.
$RECOVER_STEPS
Diagnostics saved under $DIAG_DIR/.

$(evidence)"; then
            save_state halted "$first_fail" "$now"
            safe_halt
        else
            log "halt postponed: halt notice not delivered"
        fi
    fi
    exit 0
fi

# status ok
if [[ "$prev_status" == fail || "$prev_status" == halted ]]; then
    notify "RECOVERED: all checks OK" 3 "white_check_mark,tv" \
"$HOST is back to normal at $(date '+%F %T') (uptime: $(uptime -p)).
frontend0 count=$n_fe, no D-state processes, kernel log $k_lines lines/min, recording dir=${rec_opts:-unmounted}.
last TS sample: ${ts_last:-none}"
fi
first_hard=""

# daily heartbeat (low priority, silent): absence of this message means the Pi or the watcher is dead.
# includes the daily SMART read; a non-PASSED health or growing media error count raises a separate warning
today="$(date +%F)"
if (( $(date +%-H) >= HEARTBEAT_HOUR )) && [[ "$last_heartbeat" != "$today" ]]; then
    smart="$(smart_summary)"
    media_now="$(sed -n 's/.*media_err=\([0-9]*\).*/\1/p' <<<"$smart")"
    health_now="$(sed -n 's/.*health=\([A-Za-z]*\).*/\1/p' <<<"$smart")"
    cw_now="$(sed -n 's/.*critical_warning=\([0-9a-fx]*\).*/\1/p' <<<"$smart")"
    if [[ "$health_now" != PASSED || ( "$cw_now" != 0x00 && -n "$cw_now" ) || ( -n "$media_now" && -n "$prev_media_err" && "$media_now" -gt "$prev_media_err" ) ]]; then
        notify "WARNING: SSD SMART" 4 "warning,floppy_disk" \
"SSD SMART on $HOST at $(date '+%F %T'):
$smart
previous media_err=${prev_media_err:-n/a}
(health must be PASSED, critical_warning 0x00, media_err not increasing)"
    fi
    [[ -n "$media_now" ]] && prev_media_err="$media_now"
    if notify "heartbeat: OK" 2 "green_circle" \
"$HOST alive $(date '+%F %T'), $(uptime -p). tuners=$n_fe/$EXPECTED_TUNERS, journal=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[KMG]'), recording dir=${rec_opts:-unmounted}, root free=$(df -h / | awk 'NR==2{print $4}')
SSD: $smart
last TS sample: ${ts_last:-none}"; then
        last_heartbeat="$today"
    fi
fi

save_state ok "" ""
exit 0
