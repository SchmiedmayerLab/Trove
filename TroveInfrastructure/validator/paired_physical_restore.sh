#!/bin/sh
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT
# Runs only as the unprivileged postgres user in the disposable offline container.
set -eu
export LC_ALL=C PGCONNECT_TIMEOUT=5 PGOPTIONS='-c statement_timeout=15000'
umask 077

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
check() { [ "$1" = "$2" ] || fail "$3 (expected $2, got $1)"; }
[ "$(id -un)" = postgres ] || fail 'Expected the container postgres user'
root=$(mktemp -d /tmp/trove-paired.XXXXXX)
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
    case "$kind" in
        application) identities=subjects; grants=study_grants; identity=synthetic-participant; entitlement=synthetic-study ;;
        realm) identities=accounts; grants=memberships; identity=synthetic-account; entitlement=synthetic-team ;;
        *) fail 'Unknown cluster' ;;
    esac
}

versions() {
    check "$(query "SELECT current_setting('server_version'), extversion, current_setting('timescaledb.license') FROM pg_extension WHERE extname='timescaledb'")" \
        '18.7|2.32.3|apache' "$kind database versions"
    printf '%s PostgreSQL=18.7 TimescaleDB=2.32.3 license=apache\n' "$kind"
}

# Hash ordered rows, database and role identities, role attributes, native role
# membership, and effective SQL grants. All roles are deliberately NOLOGIN.
snapshot() {
    phase=$1
    sql > "$directory/$phase.txt" <<SQL
SELECT current_database(), oid FROM pg_database WHERE datname=current_database();
SELECT * FROM $identities ORDER BY id;
SELECT * FROM $grants ORDER BY identity_id, entitlement;
SELECT * FROM restriction_log ORDER BY identity_id;
SELECT oid, rolname, rolcanlogin, rolsuper, rolinherit, rolcreaterole, rolcreatedb, rolreplication, rolbypassrls
  FROM pg_roles WHERE rolname IN ('fixture_reader','fixture_member') ORDER BY rolname;
SELECT roleid, member, grantor, admin_option, inherit_option, set_option FROM pg_auth_members
  WHERE roleid=(SELECT oid FROM pg_roles WHERE rolname='fixture_reader') ORDER BY member, grantor;
SELECT has_table_privilege('fixture_reader', '$identities', 'SELECT'),
       has_table_privilege('fixture_reader', '$grants', 'SELECT'),
       has_table_privilege('fixture_member', '$identities', 'SELECT'),
       has_table_privilege('fixture_member', '$grants', 'SELECT'),
       has_table_privilege('fixture_member', '$identities', 'UPDATE'),
       pg_has_role('fixture_member', 'fixture_reader', 'MEMBER');
SELECT relname, oid, relowner, relacl FROM pg_class
  WHERE relnamespace='public'::regnamespace AND relname IN ('$identities','$grants') ORDER BY relname;
SQL
    if [ "$kind" = application ]; then
        query 'SELECT recorded_at, subject_id, measurement FROM measurements ORDER BY recorded_at, subject_id' >> "$directory/$phase.txt"
        check "$(query "SELECT count(*) FROM timescaledb_information.hypertables WHERE hypertable_schema='public' AND hypertable_name='measurements'")" 1 'Application hypertable missing'
    fi
    digest=$(sha256sum "$directory/$phase.txt")
    printf 'STATE %s %s %s\n' "$kind" "$phase" "${digest%% *}"
    printf '%s %s rows, identities and grants:\n' "$kind" "$phase"
    cat "$directory/$phase.txt"
}

check_authority() {
    expected=$1
    check "$(query "SELECT i.id, i.identity, i.active, g.entitlement, g.active FROM $identities i JOIN $grants g ON g.identity_id=i.id ORDER BY i.id")" \
        "1|$identity|$expected|$entitlement|$expected" "$kind $phase synthetic rows"
    check "$(query "SELECT has_table_privilege('fixture_member', '$identities', 'SELECT'), has_table_privilege('fixture_member', '$grants', 'SELECT'), pg_has_role('fixture_member','fixture_reader','MEMBER'), has_table_privilege('fixture_member','$identities','UPDATE')")" \
        "$expected|$expected|$expected|f" "$kind $phase synthetic grants"
    check "$(query "SELECT count(*) FROM pg_roles WHERE rolname IN ('fixture_reader','fixture_member') AND NOT rolcanlogin AND NOT rolsuper AND NOT rolcreaterole AND NOT rolcreatedb AND NOT rolreplication AND NOT rolbypassrls")" \
        2 "$kind $phase fenced roles"
    if [ "$phase" = current ]; then
        check "$(query 'SELECT identity_id, reason FROM restriction_log')" '1|synthetic-restriction' "$kind restriction audit"
    else
        check "$(query 'SELECT count(*) FROM restriction_log')" 0 "$kind unexpected post-target restriction audit"
    fi
    if [ "$kind" = application ]; then
        if [ "$phase" = base ]; then expected_count=1; else expected_count=2; fi
        check "$(query 'SELECT count(*) FROM measurements')" "$expected_count" 'Application measurement count'
    fi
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

capture_source() {
    select_cluster "$1"
    socket="$directory/source-sock"
    mkdir -p "$socket" "$archive"
    initdb -D "$source" -U postgres --auth-local=peer --auth-host=reject --no-locale --encoding=UTF8 --wal-segsize=1 >/dev/null
    cat >> "$source/postgresql.conf" <<CONFIG
listen_addresses = ''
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
    pg_ctl -D "$source" -l "$directory/source.log" -t 30 -w start >/dev/null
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
CREATE TABLE restriction_log (identity_id integer PRIMARY KEY REFERENCES $identities(id), reason text NOT NULL);
SQL
    if [ "$kind" = application ]; then
        sql <<'SQL'
CREATE TABLE measurements (recorded_at timestamptz NOT NULL, subject_id integer REFERENCES subjects(id), measurement integer NOT NULL, PRIMARY KEY (recorded_at, subject_id));
SELECT create_hypertable('measurements', 'recorded_at');
INSERT INTO measurements VALUES ('2026-01-01T00:00:00Z', 1, 10);
SQL
    fi
    versions
    phase=base
    check_authority f
    snapshot base
    system_id=$(query 'SELECT system_identifier FROM pg_control_system()')
    printf '%s\n' "$system_id" > "$directory/system-id"
    check "$(query 'SELECT timeline_id FROM pg_control_checkpoint()')" 1 "$kind source timeline"

    # Take an online native backup before the target transaction. The manifest
    # includes checksums and the backup WAL range for native verification.
    timeout 90 pg_basebackup -D "$clone" -h "$socket" -U postgres -w -X stream --checkpoint=fast --manifest-checksums=SHA256
    timeout 90 pg_verifybackup "$clone"
    query 'SELECT pg_switch_wal()' >/dev/null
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
    phase=target
    check_authority t
    snapshot target
    query 'SELECT pg_switch_wal()' >/dev/null
    wait_archive "$target_segment"
    # Inspect the named native restore-point record in the archived timeline.
    pg_waldump --path="$archive" --timeline=1 --start="$before" --end="$target_lsn" > "$directory/target-wal.txt"
    grep -F "RESTORE_POINT" "$directory/target-wal.txt" | grep -F "$target" || fail "$kind target WAL record missing"

    # A later restriction in a different, archived WAL segment must not be
    # replayed to the target. Capture its authority independently of the clone.
    sql <<SQL
BEGIN;
UPDATE $identities SET active=false;
UPDATE $grants SET active=false;
REVOKE SELECT ON $identities, $grants FROM fixture_reader;
REVOKE fixture_reader FROM fixture_member;
INSERT INTO restriction_log VALUES (1, 'synthetic-restriction');
COMMIT;
SQL
    before_current=$(query 'SELECT pg_current_wal_insert_lsn()')
    current_lsn=$(query "SELECT pg_create_restore_point('paired_${kind}_restricted')")
    current_segment=$(query "SELECT pg_walfile_name('$current_lsn')")
    [ "$target_segment" != "$current_segment" ] || fail "$kind restriction shares target WAL segment"
    phase=current
    check_authority f
    snapshot current
    query 'SELECT pg_switch_wal()' >/dev/null
    wait_archive "$current_segment"
    pg_waldump --path="$archive" --timeline=1 --start="$before_current" --end="$current_lsn" > "$directory/current-wal.txt"
    grep -F "RESTORE_POINT" "$directory/current-wal.txt" | grep -F "paired_${kind}_restricted" || fail "$kind later WAL record missing"
    printf '%s target=%s LSN=%s archived=%s laterLSN=%s laterArchived=%s\n' "$kind" "$target" "$target_lsn" "$target_segment" "$current_lsn" "$current_segment"
    pg_ctl -D "$source" -m fast -t 30 -w stop >/dev/null
    # Only these uniquely owned container directories are removed. Neither
    # original PostgreSQL instance or data directory can service recovery.
    rm -rf "$source" "$socket"
}

restore_target() {
    select_cluster "$1"
    socket="$directory/clone-sock"
    mkdir "$socket"
    target="paired_${kind}_target"
    target_lsn=$(cat "$directory/target-lsn")
    target_segment=$(cat "$directory/target-segment")
    [ ! -e "$root/application/source" ] && [ ! -e "$root/realm/source" ] || fail 'Source data still accessible'
    [ ! -e "$clone/standby.signal" ] && [ ! -e "$clone/recovery.signal" ] || fail 'Unexpected backup recovery configuration'
    cat >> "$clone/postgresql.conf" <<CONFIG
unix_socket_directories = '$socket'
archive_mode = off
archive_command = ''
primary_conninfo = ''
primary_slot_name = ''
restore_command = 'cp $archive/%f %p'
recovery_target_name = '$target'
recovery_target_timeline = '1'
recovery_target_action = 'pause'
CONFIG
    touch "$clone/recovery.signal"
    pg_ctl -D "$clone" -l "$directory/clone.log" -t 30 -w start >/dev/null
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
    phase=restored
    check_authority t
    snapshot restored
    cmp "$directory/target.txt" "$directory/restored.txt" || fail "$kind target state mismatch"
    printf '%s restored systemIdentifier=%s timeline=1 replayLSN=%s state=paused\n' "$kind" "$(cat "$directory/system-id")" "$target_lsn"
    pg_ctl -D "$clone" -m fast -t 30 -w stop >/dev/null
}

capture_source application
capture_source realm
[ "$(cat "$root/application/system-id")" != "$(cat "$root/realm/system-id")" ] || fail 'Clusters share a native system identifier'
restore_target application
restore_target realm
printf 'Physical pair verified; sources removed, clones stopped without promotion\n'
