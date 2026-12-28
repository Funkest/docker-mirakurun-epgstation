#!/usr/bin/env bash
# db-backup: dump the EPGStation database to the recording SSD once a day. the database itself lives on the
# microSD, so a copy there would be lost with it. runs as root from db-backup.timer and notifies only on failure.
# old dumps are removed only after the new one has been verified

set -uo pipefail

# NTFY_URL, RECORDING_DIR and COMPOSE_DIR are shared with tuner-watch
# shellcheck disable=SC1090
. "${TUNER_WATCH_CONF:-/etc/tuner-watch.conf}" || exit 1

: "${NTFY_URL:?NTFY_URL must be set}"
: "${RECORDING_DIR:=/home/user/Videos}"
: "${COMPOSE_DIR:=/home/user/docker-mirakurun-epgstation}"
: "${EPGSTATION_URL:=http://localhost:8888}"
: "${DB_BACKUP_DIR:=$RECORDING_DIR/db-backup}"
: "${DB_BACKUP_KEEP:=14}"
: "${DB_BACKUP_WAIT_SEC:=7200}"   # wait this long for a running recording to end, then dump anyway (it takes ~2s)
: "${DB_BACKUP_POLL_SEC:=300}"
: "${DB_BACKUP_TRIES:=5}"         # after a boot the database needs a while
: "${DB_BACKUP_RETRY_SEC:=60}"

tmp=""
cleanup() { [[ -n "$tmp" ]] && rm -f -- "$tmp"; }
trap cleanup EXIT

fail() {
    local i
    echo "FAILED: $*" >&2
    for i in 1 2 3; do
        curl -fsS -m 20 -H "Title: [$(hostname)] database backup FAILED" -H "Priority: 4" -H "Tags: floppy_disk" \
            --data-binary "$* / details: journalctl -u db-backup" "$NTFY_URL" >/dev/null 2>&1 && exit 1
        sleep 5
    done
    echo "NOTIFY FAILED" >&2
    exit 1
}

is_recording() { curl -fsS -m 10 "$EPGSTATION_URL/api/recording?isHalfWidth=true" 2>/dev/null | grep -q '"total":[1-9]'; }

dump() {
    timeout 300 docker compose --project-directory "$COMPOSE_DIR" exec -T mysql \
        sh -c 'exec mariadb-dump --single-transaction -uroot -p"$MYSQL_ROOT_PASSWORD" epgstation' </dev/null | gzip > "$tmp"
}

# a dump is good when it was written to the end and holds the recordings
verify() { zcat -- "$tmp" 2>/dev/null | awk '/^INSERT INTO `recorded` /{r=1} {l=$0} END{exit !(r && l ~ /^-- Dump completed/)}'; }

waited=0
while (( waited < DB_BACKUP_WAIT_SEC )) && is_recording; do
    sleep "$DB_BACKUP_POLL_SEC"
    waited=$((waited + DB_BACKUP_POLL_SEC))
done

# without this check an unmounted SSD would send the dump to the microSD
mountpoint -q "$RECORDING_DIR" || fail "$RECORDING_DIR is not mounted"
mkdir -p "$DB_BACKUP_DIR" || fail "cannot create $DB_BACKUP_DIR"
chown --reference="$RECORDING_DIR" "$DB_BACKUP_DIR"

out="$DB_BACKUP_DIR/epgstation_$(date +%Y%m%d_%H%M%S).sql.gz"
tmp="$out.part"
umask 077
for ((i = 1; ; i++)); do
    dump && verify && break
    (( i >= DB_BACKUP_TRIES )) && fail "no complete dump after $i tries"
    sleep "$DB_BACKUP_RETRY_SEC"
done
chown --reference="$RECORDING_DIR" "$tmp" && sync "$tmp" && mv -- "$tmp" "$out" || fail "cannot save $out"
tmp=""

files=("$DB_BACKUP_DIR"/epgstation_[0-9]*_[0-9]*.sql.gz)   # the glob sorts oldest first
while (( ${#files[@]} > DB_BACKUP_KEEP )); do
    rm -f -- "${files[0]}"
    files=("${files[@]:1}")
done
echo "saved $out ($(stat -c %s "$out") bytes, waited ${waited}s, tries $i, kept ${#files[@]})"
