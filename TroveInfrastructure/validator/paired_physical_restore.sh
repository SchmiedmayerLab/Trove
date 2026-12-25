#!/bin/sh
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT
# Runs only as the unprivileged postgres user in a disposable container. Without an argument it verifies the
# offline pair. With init, base or restore it prepares or recovers the cluster named by DATABASE_NAME.
set -eu
export LC_ALL=C PGCONNECT_TIMEOUT=5 PGOPTIONS='-c statement_timeout=15000'
umask 077

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
check() { [ "$1" = "$2" ] || fail "$3 (expected $2, got $1)"; }
[ "$(id -un)" = postgres ] || fail 'Expected the container postgres user'
step=${1:-pair}
if [ "$step" = pair ]; then
    root=$(mktemp -d /tmp/trove-paired.XXXXXX)
else
    root=/tmp/trove-reconcile
fi
# Preserve synthetic server diagnostics on failure before --rm discards storage.
report_failure() {
    status=$?
    if [ "$status" -ne 0 ]; then
        for log in "$root"/*/*.log; do
            [ ! -f "$log" ] || cat "$log" >&2
        done
    fi
}
trap report_failure 0

for tool in postgres initdb pg_ctl pg_basebackup pg_verifybackup pg_waldump; do
    check "$("$tool" --version)" "$tool (PostgreSQL) 18.7" "$tool version"
done
printf 'PostgreSQL 18.7 tools verified\n'

sql() {
    psql -X -w -v ON_ERROR_STOP=1 -qAt -h "$socket" -U postgres -d "$database" "$@"
}
query() { sql -c "$1"; }

select_cluster() {
    kind=$1
    directory="$root/$kind"
    source="$directory/source"
    clone="$directory/clone"
    archive="$directory/archive"
    database=$kind
    listen=''
    case "$kind" in
        application) identities=subjects; grants=study_grants; identity=synthetic-participant; entitlement=synthetic-study ;;
        realm) identities=accounts; grants=memberships; identity=synthetic-account; entitlement=synthetic-team ;;
        trove_restart_*) listen='*' ;;
        *) fail 'Unknown cluster' ;;
    esac
}

versions() {
    check "$(query "SELECT current_setting('server_version'), extversion, current_setting('timescaledb.license') FROM pg_extension WHERE extname='timescaledb'")" \
        '18.7|2.32.3|apache' "$kind database versions"
    printf '%s PostgreSQL=18.7 TimescaleDB=2.32.3 license=apache\n' "$kind"
}

observe() {
    phase=$1
    replay=''
    if [ "$phase" = restored ]; then replay=$(cat "$directory/target-lsn"); fi
    sql -v expected_database="$kind" -v expected_system="$(cat "$directory/system-id")" \
        -v phase="$phase" -v replay="$replay" <<'SQL'
# DATABASE_EVIDENCE_SQL
SQL
}

snapshot() {
    observe "$1" > "$directory/$1.txt"
    if [ "$kind" = application ]; then tables=4; else tables=3; fi
    check "$(grep -c '^table|' "$directory/$phase.txt")" "$tables" "$kind table evidence"
    if [ "$phase" != base ]; then
        check "$(head -n 1 "$directory/$phase.txt")" "$(head -n 1 "$directory/base.txt")" "$kind database identity"
    fi
    for category in memberships grants roles schema; do
        entry=$(grep "^$category|" "$directory/$phase.txt") || fail "Missing $category evidence"
        if [ "$phase" = current ]; then
            prior=$(grep "^$category|" "$directory/target.txt") || fail "Missing target $category"
            if [ "$category" = roles ] || [ "$category" = schema ]; then
                check "$entry" "$prior" "$kind $category changed"
            else
                [ "$entry" != "$prior" ] || fail "$kind later change missing from $category"
            fi
        fi
    done
    digest=$(sha256sum "$directory/$phase.txt")
    printf 'STATE %s %s %s\n' "$kind" "$phase" "${digest%% *}"
    printf '%s %s database identity, counts and digests:\n' "$kind" "$phase"
    cat "$directory/$phase.txt"
}

wait_archive() {
    segment=$1
    case "$segment" in *[!0-9A-F]*|'') fail 'Invalid WAL segment name' ;; esac
    [ "${#segment}" -eq 24 ] || fail 'Invalid WAL segment length'
    attempt=0
    while [ ! -f "$archive/$segment" ] || [ "$(wc -c < "$archive/$segment")" -ne 1048576 ]; do
        attempt=$((attempt + 1))
        [ "$attempt" -lt 60 ] || fail "$kind WAL archive timed out: $segment"
        sleep 1
    done
}

create_cluster() {
    socket="$directory/source-sock"
    mkdir -p "$socket" "$archive"
    initdb -D "$source" -U postgres --auth-local=peer --auth-host=reject --no-locale --encoding=UTF8 --wal-segsize=1 >/dev/null
    cat >> "$source/postgresql.conf" <<CONFIG
listen_addresses = '$listen'
unix_socket_directories = '$socket'
unix_socket_permissions = 0700
shared_preload_libraries = 'timescaledb'
timescaledb.license = 'apache'
shared_buffers = '32MB'
max_connections = 20
wal_level = replica
max_wal_senders = 2
min_wal_size = '8MB'
max_wal_size = '64MB'
archive_mode = on
archive_command = 'if test -f $archive/%f; then cmp %p $archive/%f; else cp %p $archive/%f.tmp && mv $archive/%f.tmp $archive/%f; fi'
hot_standby = on
CONFIG
}

start_source() {
    pg_ctl -D "$source" -l "$directory/source.log" -t 30 -w start >/dev/null
    psql -X -w -v ON_ERROR_STOP=1 -qAt -h "$socket" -U postgres -d postgres -c 'SELECT system_identifier FROM pg_control_system()' > "$directory/system-id"
}

take_base() {
    timeout 90 pg_basebackup -D "$clone" -h "$socket" -U postgres -w -X stream --checkpoint=fast --manifest-checksums=SHA256
    timeout 90 pg_verifybackup "$clone"
    query 'SELECT pg_switch_wal()' >/dev/null
}

stop_source() {
    pg_ctl -D "$source" -m fast -t 30 -w stop >/dev/null
    # Only these uniquely owned container directories are removed. No
    # original PostgreSQL instance or data directory can service recovery.
    rm -rf "$source" "$socket"
}

prepare_clone() {
    socket="$directory/clone-sock"
    mkdir "$socket"
    [ ! -e "$source" ] || fail 'Source data still accessible'
    if [ -e "$clone/standby.signal" ] || [ -e "$clone/recovery.signal" ]; then fail 'Unexpected backup recovery configuration'; fi
    cat >> "$clone/postgresql.conf" <<CONFIG
unix_socket_directories = '$socket'
archive_mode = off
archive_command = ''
primary_conninfo = ''
primary_slot_name = ''
restore_command = 'cp $archive/%f %p'
CONFIG
}

start_clone() {
    touch "$clone/recovery.signal"
    pg_ctl -D "$clone" -l "$directory/clone.log" -t 30 -w start >/dev/null
}

capture_source() {
    select_cluster "$1"
    create_cluster
    start_source
    database=postgres
    query "CREATE DATABASE $kind"
    database=$kind
    sql <<SQL
CREATE EXTENSION timescaledb VERSION '2.32.3';
CREATE ROLE fixture_reader NOLOGIN;
CREATE ROLE fixture_member NOLOGIN INHERIT;
CREATE TABLE $identities (id integer PRIMARY KEY, identity text UNIQUE NOT NULL, active boolean NOT NULL);
CREATE TABLE $grants (identity_id integer REFERENCES $identities(id), entitlement text NOT NULL, active boolean NOT NULL, PRIMARY KEY (identity_id, entitlement));
INSERT INTO $identities VALUES (1, '$identity', false);
INSERT INTO $grants VALUES (1, '$entitlement', false);
CREATE TABLE change_log (identity_id integer PRIMARY KEY REFERENCES $identities(id), reason text NOT NULL);
CREATE FUNCTION reject_history_change() RETURNS trigger LANGUAGE plpgsql AS
'BEGIN RAISE EXCEPTION ''immutable change history''; END;';
CREATE TRIGGER immutable_history BEFORE UPDATE OR DELETE ON change_log
FOR EACH ROW EXECUTE FUNCTION reject_history_change();
SQL
    if [ "$kind" = application ]; then
        sql <<'SQL'
CREATE TABLE measurements (recorded_at timestamptz NOT NULL, subject_id integer REFERENCES subjects(id), measurement integer NOT NULL, PRIMARY KEY (recorded_at, subject_id));
SELECT create_hypertable('measurements', 'recorded_at');
INSERT INTO measurements VALUES ('2026-01-01T00:00:00Z', 1, 10);
SQL
    fi
    versions
    check "$(query 'SELECT timeline_id FROM pg_control_checkpoint()')" 1 "$kind source timeline"

    snapshot base

    # Take an online native backup before the target transaction. The manifest
    # includes checksums and the backup WAL range for native verification.
    take_base
    sql <<SQL
BEGIN;
UPDATE $identities SET active=true;
UPDATE $grants SET active=true;
GRANT SELECT ON $identities, $grants TO fixture_reader;
GRANT fixture_reader TO fixture_member;
COMMIT;
SQL
    if [ "$kind" = application ]; then
        query "INSERT INTO measurements VALUES ('2026-01-01T00:01:00Z', 1, 20)"
    fi
    before=$(query 'SELECT pg_current_wal_insert_lsn()')
    target="paired_${kind}_target"
    target_lsn=$(query "SELECT pg_create_restore_point('$target')")
    target_segment=$(query "SELECT pg_walfile_name('$target_lsn')")
    printf '%s\n' "$target_lsn" > "$directory/target-lsn"
    printf '%s\n' "$target_segment" > "$directory/target-segment"
    [ ! -e "$clone/pg_wal/$target_segment" ] || fail "$kind target WAL already present in base backup"
    snapshot target
    query 'SELECT pg_switch_wal()' >/dev/null
    wait_archive "$target_segment"
    # Inspect the named native restore-point record in the archived timeline.
    pg_waldump --path="$archive" --timeline=1 --start="$before" --end="$target_lsn" > "$directory/target-wal.txt"
    grep -F "RESTORE_POINT" "$directory/target-wal.txt" | grep -F "$target" || fail "$kind target WAL record missing"

    # A later change in a different, archived WAL segment must not be replayed
    # to the target. Observe it independently of the clone.
    sql <<SQL
BEGIN;
UPDATE $identities SET active=false;
UPDATE $grants SET active=false;
REVOKE SELECT ON $identities, $grants FROM fixture_reader;
REVOKE fixture_reader FROM fixture_member;
INSERT INTO change_log VALUES (1, 'synthetic-change');
COMMIT;
SQL
    # Negative control before the final restore point. Restore the trigger before observing the current state.
    query 'ALTER TABLE public.change_log DISABLE TRIGGER immutable_history'
    observe current > "$directory/disabled.txt"
    query 'ALTER TABLE public.change_log ENABLE TRIGGER immutable_history'
    before_current=$(query 'SELECT pg_current_wal_insert_lsn()')
    current_lsn=$(query "SELECT pg_create_restore_point('paired_${kind}_later')")
    current_segment=$(query "SELECT pg_walfile_name('$current_lsn')")
    [ "$target_segment" != "$current_segment" ] || fail "$kind later change shares target WAL segment"
    snapshot current
    disabled=$(grep '^schema|' "$directory/disabled.txt") || fail 'Missing disabled trigger evidence'
    [ "$disabled" != "$(grep '^schema|' "$directory/current.txt")" ] || fail 'Disabled trigger went undetected'
    check "$(grep -v '^schema|' "$directory/disabled.txt")" "$(grep -v '^schema|' "$directory/current.txt")" \
        "$kind trigger control changed other evidence"
    query 'SELECT pg_switch_wal()' >/dev/null
    wait_archive "$current_segment"
    pg_waldump --path="$archive" --timeline=1 --start="$before_current" --end="$current_lsn" > "$directory/current-wal.txt"
    grep -F "RESTORE_POINT" "$directory/current-wal.txt" | grep -F "paired_${kind}_later" || fail "$kind later WAL record missing"
    printf '%s target=%s LSN=%s archived=%s laterLSN=%s laterArchived=%s\n' "$kind" "$target" "$target_lsn" "$target_segment" "$current_lsn" "$current_segment"
    stop_source
}

restore_target() {
    select_cluster "$1"
    target="paired_${kind}_target"
    target_lsn=$(cat "$directory/target-lsn")
    target_segment=$(cat "$directory/target-segment")
    if [ -e "$root/application/source" ] || [ -e "$root/realm/source" ]; then fail 'Source data still accessible'; fi
    prepare_clone
    cat >> "$clone/postgresql.conf" <<CONFIG
recovery_target_name = '$target'
recovery_target_timeline = '1'
recovery_target_action = 'pause'
CONFIG
    start_clone
    attempt=0
    while [ "$(query 'SELECT pg_get_wal_replay_pause_state()')" != paused ]; do
        attempt=$((attempt + 1))
        [ "$attempt" -lt 30 ] || fail "$kind recovery did not pause"
        sleep 1
    done
    versions
    check "$(query 'SELECT pg_is_in_recovery(), pg_get_wal_replay_pause_state(), pg_last_wal_replay_lsn(), timeline_id FROM pg_control_checkpoint()')" \
        "t|paused|$target_lsn|1" "$kind exact native recovery target"
    grep -F "restored log file \"$target_segment\" from archive" "$directory/clone.log" || fail "$kind target WAL was not restored from archive"
    grep -F "recovery stopping at restore point \"$target\"" "$directory/clone.log" || fail "$kind named target not reached"
    check "$(query 'SELECT system_identifier FROM pg_control_system()')" "$(cat "$directory/system-id")" "$kind restored native system identifier"
    snapshot restored
    cmp "$directory/target.txt" "$directory/restored.txt" || fail "$kind target state mismatch"
    printf '%s restored systemIdentifier=%s timeline=1 replayLSN=%s state=paused\n' "$kind" "$(cat "$directory/system-id")" "$target_lsn"
    pg_ctl -D "$clone" -m fast -t 30 -w stop >/dev/null
}

# The server's own schema replaces the synthetic tables: the server migrates between init and base, and
# the caller seeds its rows between base and restore. Only the table owner can connect over the network.
init_database() {
    create_cluster
    printf '%s\n' 'max_connections = 100' 'timescaledb.telemetry_level = off' >> "$source/postgresql.conf"
    printf '%s\n' 'local all postgres peer' 'local replication postgres peer' "host $kind trove_operator all scram-sha-256" > "$source/pg_hba.conf"
    start_source
    database=postgres
    sql <<'SQL'
\getenv password DATABASE_PASSWORD
CREATE ROLE trove_operator LOGIN CREATEROLE PASSWORD :'password';
GRANT pg_read_all_settings TO trove_operator;
SQL
    query "CREATE DATABASE $kind OWNER trove_operator"
    database=$kind
    query "CREATE EXTENSION timescaledb VERSION '2.32.3'"
    versions
}

restore_to_end() {
    last_segment=$(query 'SELECT pg_walfile_name(pg_current_wal_insert_lsn())')
    query 'SELECT pg_switch_wal()' >/dev/null
    wait_archive "$last_segment"
    [ ! -e "$clone/pg_wal/$last_segment" ] || fail "$kind last WAL already present in base backup"
    stop_source
    prepare_clone
    start_clone
    attempt=0
    while [ "$(query 'SELECT pg_is_in_recovery()')" != f ]; do
        attempt=$((attempt + 1))
        [ "$attempt" -lt 30 ] || fail "$kind recovery did not end"
        sleep 1
    done
    versions
    grep -F "restored log file \"$last_segment\" from archive" "$directory/clone.log" || fail "$kind last WAL was not restored from archive"
    check "$(query 'SELECT system_identifier FROM pg_control_system()')" "$(cat "$directory/system-id")" "$kind restored native system identifier"
    check "$(query 'SELECT left(pg_walfile_name(pg_current_wal_lsn()), 8)')" 00000002 "$kind restored timeline"
}

if [ "$step" != pair ]; then
    select_cluster "$DATABASE_NAME"
    socket="$directory/source-sock"
fi
case "$step" in
    init) init_database ;;
    base) take_base ;;
    restore) restore_to_end ;;
    pair)
        capture_source application
        capture_source realm
        [ "$(cat "$root/application/system-id")" != "$(cat "$root/realm/system-id")" ] || fail 'Clusters share a native system identifier'
        restore_target application
        restore_target realm
        printf 'Physical pair verified; sources removed, clones stopped without promotion\n'
        ;;
    *) fail 'Unknown step' ;;
esac
