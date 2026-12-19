#!/bin/sh
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Runs in the test directory's container: installs OpenLDAP at one version, checks that slapd and its libraries share
# that version, loads the synthetic entries and starts slapd. start.sh passes the version.

set -eu

version=$1
packages="libldap-2.6 openldap-2.6 openldap-2.6-back-mdb"
for package in $packages; do
    set -- "$@" "$package=$version"
done
shift
apk add --no-cache "$@" >/dev/null

# slapd needs libldap.so.2, which libldap-2.6 and libldap-2.7 both provide; another version of the library or of any
# OpenLDAP package fails here, for example after the base image moved.
installed=$(apk info -v)
for package in $packages; do
    if ! printf '%s\n' "$installed" | grep -Fqx "$package-$version"; then
        echo "OpenLDAP package $package-$version is not installed" >&2
        exit 1
    fi
done
mismatched=$(printf '%s\n' "$installed" | awk -v version="$version" '
    /^(lib)?(openldap|ldap)/ {
        expected = 0
        split("libldap-2.6 openldap-2.6 openldap-2.6-back-mdb", names, " ")
        for (index_ in names) if ($0 == names[index_] "-" version) expected = 1
        if (!expected) print
    }')
if [ -n "$mismatched" ]; then
    echo "OpenLDAP packages do not share version $version: $mismatched" >&2
    exit 1
fi
for library in /usr/lib/libldap.so.2 /usr/lib/liblber.so.2; do
    owner=$(apk info --who-owns "$library")
    if [ "$owner" != "$library is owned by libldap-2.6-$version" ]; then
        echo "$library does not come from libldap-2.6-$version: $owner" >&2
        exit 1
    fi
done

mkdir -p /var/lib/openldap/data
slapadd -q -f /directory/slapd.conf -l /directory/people.ldif
exec slapd -d 0 -f /directory/slapd.conf -h 'ldap:/// ldaps:///'
