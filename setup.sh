#!/bin/sh
# prepares a fresh clone for `docker compose up -d`. safe to run again: existing files and images are kept
set -eu
cd "$(dirname "$0")"

if [ ! -f .env ]; then
    echo "copy .env.sample to .env and set the passwords first" >&2
    exit 1
fi
. ./.env
for v in "${MYSQL_PASSWORD:-}" "${MYSQL_ROOT_PASSWORD:-}"; do
    case "$v" in
        ''|*[!A-Za-z0-9]*) echo ".env: passwords must be letters and digits, not empty" >&2; exit 1 ;;
    esac
done

# EPGStation cannot read the password from the environment, so it is written into config.yml here.
# config.local.yml (channelOrder / excludeChannels) is not in the repo because it reveals the area
local_config=epgstation/config/config.local.yml
if [ -e epgstation/config/config.yml ]; then
    echo "epgstation/config/config.yml: exists, kept"
else
    [ -e "$local_config" ] || { echo "$local_config: none, channels are neither sorted nor excluded" >&2; local_config=/dev/null; }
    sed -e "s/__MYSQL_PASSWORD__/$MYSQL_PASSWORD/" -e "/^# __CONFIG_LOCAL__\$/{r $local_config" -e 'd;}' \
        epgstation/config/config.production.yml > epgstation/config/config.yml
    echo "epgstation/config/config.yml: created"
fi
[ -e mirakurun/conf/channels.yml ] || echo "mirakurun/conf/channels.yml: none, restore it or run a channel scan" >&2

[ "${1:-}" = "--config-only" ] && exit 0

# debian.Dockerfile copies ffmpeg from this image
if ! docker image inspect epgstation-prod-backup:pre-fork >/dev/null 2>&1; then
    docker build -f epgstation/ffmpeg.Dockerfile -t epgstation-prod-backup:pre-fork epgstation
fi
docker compose pull mirakurun mysql
docker compose build epgstation
