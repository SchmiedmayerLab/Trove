#!/usr/bin/env bash
# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

set -euo pipefail

if [[ $# != 3 && ( $# != 4 || $4 != --fetch ) ]]; then
    echo "Usage: stage.sh {arm64|amd64} package-directory new-image-context [--fetch]" >&2
    exit 2
fi
arch=$1
case "$arch" in
    arm64)
        extension_sha=2a6d13de14bc33e091456eebb8c1a8337514372bea65ca0668e8494d5dc06069
        loader_sha=300247ed2f89f7f0189da50af289d7573f3a01f3917c6a1119cfbe4758cc98d6
        ;;
    amd64)
        extension_sha=a01b814a8ca285352f0bbb93aeb46666118fd79882b0eb797e3a4664a54aa3df
        loader_sha=f654aa0a6e266217ff0dfcf9b1ac90fd7dd431f3eeefa98081cc5d262dde57b8
        ;;
    *)
        echo "Unsupported architecture: $1" >&2
        exit 2
        ;;
esac

extension=timescaledb-2-oss-postgresql-18
loader=timescaledb-2-loader-postgresql-18
version=2.32.3~debian13-1807
origin=https://packagecloud.io/timescale/timescaledb/packages/debian/trixie
context=$3
package_url() {
    printf '%s/%s_%s_%s.deb/download.deb?distro_version_id=221' "$origin" "$1" "$version" "$arch"
}
if [[ ${4:-} == --fetch ]]; then
    mkdir "$2"
    for package in "$extension" "$loader"; do
        curl --fail --silent --show-error --location --retry 3 --proto '=https' --proto-redir '=https' \
            --output "$2/$package.deb" "$(package_url "$package")"
    done
fi
(
    cd "$2"
    printf '%s  %s\n' "$extension_sha" "$extension.deb" "$loader_sha" "$loader.deb" |
        shasum -a 256 --check
)
unpacked=$(mktemp -d)
trap 'rm -rf -- "$unpacked"' EXIT
library=usr/lib/postgresql/18/lib
share=usr/share/postgresql/18/extension
ar -p "$2/$extension.deb" data.tar.xz | tar -xJf - -C "$unpacked" \
    "./$library/timescaledb-2.32.3.so" "./$share/timescaledb--2.32.3.sql" "./usr/share/doc/$extension/copyright"
ar -p "$2/$loader.deb" data.tar.xz | tar -xJf - -C "$unpacked" \
    "./$library/timescaledb.so" "./$share/timescaledb.control" "./usr/share/doc/$loader/copyright"

mkdir "$context"
mkdir -p "$context/lib" "$context/share/extension" "$context/licenses/$extension" "$context/licenses/$loader" \
    "$context/inventory/etc" "$context/inventory/var/lib/dpkg"
cp -p "$unpacked/$library/"*.so "$context/lib/"
cp -p "$unpacked/$share/"* "$context/share/extension/"
cp -p "$unpacked/usr/share/doc/$extension/copyright" "$context/licenses/$extension/"
cp -p "$unpacked/usr/share/doc/$loader/copyright" "$context/licenses/$loader/"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cp -p "$script_dir/LICENSE.Apache-2.0" "$context/licenses/"
# Dpkg-format inventory of the two source packages represented by files in this
# image. Trixie is the package build suite and the required operand ABI.
printf 'ID=debian\nVERSION_ID="13"\nVERSION_CODENAME=trixie\n' > "$context/inventory/etc/os-release"
# The Debian scanner identifies the package inventory by this version marker.
printf '13\n' > "$context/inventory/etc/debian_version"
for package in "$extension" "$loader"; do
    control=$(ar -p "$2/$package.deb" control.tar.xz | tar -xJOf - ./control)
    grep -Fxq "Package: $package" <<< "$control"
    grep -Fxq "Version: $version" <<< "$control"
    grep -Fxq "Architecture: $arch" <<< "$control"
    printf '%s\nStatus: install ok installed\n\n' "$control"
done > "$context/inventory/var/lib/dpkg/status"
printf '%s  %s\n' "$extension_sha" "$(package_url "$extension")" \
    "$loader_sha" "$(package_url "$loader")" > "$context/licenses/packages.sha256"
(
    cd "$context"
    shasum -a 256 lib/*.so share/extension/* licenses/*/copyright licenses/LICENSE.Apache-2.0
) > "$context/licenses/payload.sha256"
cp -p "$script_dir/Dockerfile" "$context/Dockerfile"
