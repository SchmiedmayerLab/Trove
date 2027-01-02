#!/bin/sh
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT
# Executed exclusively inside the fixture's private PostgreSQL container.
set -eu
export LC_ALL=C PGCONNECT_TIMEOUT=5 PGOPTIONS='-c statement_timeout=15000'
umask 077
root=/tmp/trove-realm
source=$root/source
clone=$root/clone
archive=$root/archive
socket=$root/source-sock

check() { [ "$1" = "$2" ] || exit 1; }
sql() { psql -X -w -v ON_ERROR_STOP=1 -qAt -h "$socket" -U postgres -d keycloak "$@"; }
query() { sql -c "$1"; }

case "$1" in
    init)
        check "$(id -un)" postgres
        for tool in postgres initdb pg_ctl pg_basebackup pg_verifybackup pg_waldump; do
            check "$("$tool" --version)" "$tool (PostgreSQL) 18.7"
        done
        mkdir "$root"
        mkdir "$socket" "$archive"
        initdb -D "$source" -U postgres --auth-local=peer --auth-host=scram-sha-256 --no-locale --encoding=UTF8 --wal-segsize=1 >/dev/null
        cat >> "$source/postgresql.conf" <<CONFIG
listen_addresses = '127.0.0.1'
unix_socket_directories = '$socket'
unix_socket_permissions = 0700
shared_buffers = '32MB'
max_connections = 30
wal_level = replica
max_wal_senders = 2
min_wal_size = '8MB'
max_wal_size = '64MB'
archive_mode = on
archive_command = 'if test -f $archive/%f; then cmp %p $archive/%f; else cp %p $archive/%f.tmp && mv $archive/%f.tmp $archive/%f; fi'
hot_standby = on
CONFIG
        pg_ctl -D "$source" -l "$root/source.log" -t 30 -w start >/dev/null
        psql -X -w -qAt -v ON_ERROR_STOP=1 -h "$socket" -U postgres -d postgres <<'SQL'
\getenv password FIXTURE_DB_PASSWORD
CREATE ROLE fixture_keycloak LOGIN PASSWORD :'password';
CREATE DATABASE keycloak OWNER fixture_keycloak;
SQL
        check "$(query "SELECT current_setting('server_version')")" 18.7
        check "$(query 'SELECT timeline_id FROM pg_control_checkpoint()')" 1
        query 'SELECT system_identifier FROM pg_control_system()' > "$root/system-id"
        ;;
    base)
        timeout 90 pg_basebackup -D "$clone" -h "$socket" -U postgres -w -X stream --checkpoint=fast --manifest-checksums=SHA256 >/dev/null
        timeout 90 pg_verifybackup "$clone" >/dev/null
        query 'SELECT pg_switch_wal()' >/dev/null
        ;;
    target|current)
        phase=$1
        name="realm_fixture_$phase"
        before=$(query 'SELECT pg_current_wal_insert_lsn()')
        lsn=$(query "SELECT pg_create_restore_point('$name')")
        segment=$(query "SELECT pg_walfile_name('$lsn')")
        case "$segment" in *[!0-9A-F]*|'') exit 1 ;; esac
        check "${#segment}" 24
        printf '%s\n' "$lsn" > "$root/$phase-lsn"
        printf '%s\n' "$segment" > "$root/$phase-segment"
        if [ "$phase" = target ]; then
            [ ! -e "$clone/pg_wal/$segment" ]
        else
            [ "$segment" != "$(cat "$root/target-segment")" ]
        fi
        query 'SELECT pg_switch_wal()' >/dev/null
        attempt=0
        while [ ! -f "$archive/$segment" ] || [ "$(wc -c < "$archive/$segment" | tr -d ' ')" != 1048576 ]; do
            attempt=$((attempt + 1))
            [ "$attempt" -lt 60 ]
            sleep 1
        done
        pg_waldump --path="$archive" --timeline=1 --start="$before" --end="$lsn" > "$root/restore-point.txt"
        grep -F RESTORE_POINT "$root/restore-point.txt" | grep -F "$name" >/dev/null
        ;;
    restore)
        pg_ctl -D "$source" -m fast -t 30 -w stop >/dev/null
        socket=$root/clone-sock
        mkdir "$socket"
        [ ! -e "$clone/standby.signal" ] && [ ! -e "$clone/recovery.signal" ]
        cat >> "$clone/postgresql.conf" <<CONFIG
listen_addresses = ''
unix_socket_directories = '$socket'
archive_mode = off
archive_command = ''
primary_conninfo = ''
primary_slot_name = ''
restore_command = 'cp $archive/%f %p'
recovery_target_name = 'realm_fixture_target'
recovery_target_timeline = '1'
recovery_target_action = 'pause'
CONFIG
        touch "$clone/recovery.signal"
        pg_ctl -D "$clone" -l "$root/clone.log" -t 30 -w start >/dev/null
        attempt=0
        while [ "$(query 'SELECT pg_get_wal_replay_pause_state()')" != paused ]; do
            attempt=$((attempt + 1))
            [ "$attempt" -lt 30 ]
            sleep 1
        done
        lsn=$(cat "$root/target-lsn")
        segment=$(cat "$root/target-segment")
        check "$(query 'SELECT pg_is_in_recovery(), pg_get_wal_replay_pause_state(), pg_last_wal_replay_lsn(), timeline_id FROM pg_control_checkpoint()')" "t|paused|$lsn|1"
        check "$(query 'SELECT system_identifier FROM pg_control_system()')" "$(cat "$root/system-id")"
        check "$(query "SELECT current_setting('listen_addresses')")" ''
        check "$(query "SELECT current_setting('transaction_read_only')")" on
        check "$(query "SELECT current_setting('server_version')")" 18.7
        grep -F "restored log file \"$segment\" from archive" "$root/clone.log" >/dev/null
        grep -F 'recovery stopping at restore point "realm_fixture_target"' "$root/clone.log" >/dev/null
        printf 'target=%s later=%s targetWAL=%s laterWAL=%s timeline=1 replay=paused native-system-identity=matched\n' \
            "$lsn" "$(cat "$root/current-lsn")" "$segment" "$(cat "$root/current-segment")"
        ;;
    *) exit 1 ;;
esac
