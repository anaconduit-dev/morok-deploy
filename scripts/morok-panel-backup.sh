#!/usr/bin/env bash
# Dumps the panel database (custom format) and keeps the newest N dumps.
# Runs as the `postgres` user (peer authentication); see systemd/morok-panel-backup.service.
#
# Restore into an empty database (as postgres):
#   createdb morok_panel_restore
#   pg_restore --no-owner --role=morok_panel -d morok_panel_restore /var/backups/morok-panel/<file>.dump
# The dump holds secrets encrypted with APP_MASTER_KEY: keep that key (panel.env) somewhere safe, too.
set -euo pipefail

DB="${MOROK_DB:-morok_panel}"
DIR="${MOROK_BACKUP_DIR:-/var/backups/morok-panel}"
KEEP="${MOROK_BACKUP_KEEP:-7}"

umask 077
mkdir -p "$DIR"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
tmp="$DIR/.${DB}-${stamp}.dump.partial"
out="$DIR/${DB}-${stamp}.dump"
trap 'rm -f "$tmp"' EXIT

pg_dump --format=custom --no-owner --file "$tmp" "$DB"
pg_restore --list "$tmp" >/dev/null   # refuse to keep a dump that cannot be read back
mv "$tmp" "$out"

# Rotation: newest $KEEP files stay.
# shellcheck disable=SC2012
ls -1t "$DIR/${DB}"-*.dump 2>/dev/null | tail -n "+$((KEEP + 1))" | xargs -r rm -f --
echo "backup written: $out"
