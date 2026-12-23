#!/bin/bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# Captures the App Store screenshots from the running app against a disposable local stack.
# The study and the participant are synthetic. Every capture uses the devices and runtime below.

set -euo pipefail

# The App Store sizes for iPhone and iPad, as model and portrait pixel size.
devices=("iPhone 18 Pro Max|1320 2868" "iPad Pro 13-inch (M5)|2064 2752")
runtime=com.apple.CoreSimulator.SimRuntime.iOS-27-2
names=(01-Studies 02-Study 03-Consent 04-Health-Data)

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
bash scripts/check-xcode.sh
output="$root/TroveiOS/fastlane/screenshots/en-US"
work="$(mktemp -d "${TMPDIR:-/tmp}/trove-store-screenshots.XXXXXX")"
simulator=""

stop_stack() {
    if [ -f "$work/environment" ]; then
        # shellcheck disable=SC1091  # written by start-ui-test-stack.sh
        (set -a; . "$work/environment"; bash TroveiOS/scripts/stop-ui-test-stack.sh)
        rm -f "$work/environment"
    fi
}

clean_up() {
    stop_stack || true
    [ -z "$simulator" ] || xcrun simctl delete "$simulator" || true
    rm -rf "$work"
}
trap clean_up EXIT

if [ -z "${KEYCLOAK_HOME:-}" ]; then
    # Build and Test owns the pinned Keycloak release.
    workflow=.github/workflows/build-and-test.yml
    version="$(sed -n 's/^ *KEYCLOAK_VERSION: //p' "$workflow")"
    checksum="$(sed -n 's/^ *KEYCLOAK_SHA256: //p' "$workflow")"
    curl --fail --location --silent --show-error --retry 3 --output "$work/keycloak.tar.gz" \
        "https://github.com/keycloak/keycloak/releases/download/$version/keycloak-$version.tar.gz"
    echo "$checksum  $work/keycloak.tar.gz" | shasum --algorithm 256 --check
    tar --extract --gzip --file "$work/keycloak.tar.gz" --directory "$work"
    export KEYCLOAK_HOME="$work/keycloak-$version"
fi
if [ -z "${JAVA_HOME:-}" ]; then
    if ! brew list --versions openjdk@21 > /dev/null; then
        if [ "${CI:-}" != true ]; then
            echo "Keycloak needs Java 21. Set JAVA_HOME or run: brew install openjdk@21" >&2
            exit 1
        fi
        brew install --quiet openjdk@21
    fi
    JAVA_HOME="$(brew --prefix openjdk@21)/libexec/openjdk.jdk/Contents/Home"
    export JAVA_HOME
fi
if [ -z "${TROVE_UI_TEST_SERVER_BINARY:-}" ]; then
    swift build --package-path TroveServer --force-resolved-versions --product TroveServer
    TROVE_UI_TEST_SERVER_BINARY="$(swift build --package-path TroveServer --show-bin-path)/TroveServer"
    export TROVE_UI_TEST_SERVER_BINARY
fi

mkdir "$work/images"
action="test"
for device in "${devices[@]}"; do
    model="${device%%|*}"
    size="${device##*|}"

    # A fresh stack for every device, because the walk enrolls the participant.
    for _ in {1..60}; do
        ! python3 TroveiOS/scripts/check-ui-test-ports.py 2> /dev/null || break
        sleep 1
    done
    GITHUB_ENV="$work/environment" RUNNER_TEMP="$work" bash TroveiOS/scripts/start-ui-test-stack.sh
    env -u GITHUB_OUTPUT TROVE_UI_TEST_STUDY_TITLE="Daily Activity Study" \
        KEYCLOAK_DEV_PASSWORD="$(jq --raw-output '.users[] | select(.username == "alice@example.com") | .credentials[] | select(.type == "password") | .value' TroveInfrastructure/docker/keycloak/realm.json)" \
        bash TroveiOS/scripts/seed-ui-test.sh

    simulator="$(xcrun simctl create "Trove Screenshots" "$model" "$runtime")"
    xcrun simctl bootstatus "$simulator" -b
    xcrun simctl ui "$simulator" appearance light
    xcrun simctl status_bar "$simulator" override --time '9:41' --batteryState charged --batteryLevel 100 --wifiBars 3 --cellularBars 4

    result="$work/$model.xcresult"
    TEST_RUNNER_TROVE_STORE_SCREENSHOTS=1 xcodebuild "$action" \
        -project TroveiOS/Trove.xcodeproj \
        -scheme Trove \
        -onlyUsePackageVersionsFromResolvedFile \
        -destination "platform=iOS Simulator,id=$simulator" \
        -only-testing:TroveUITests/TroveUITests/testStoreScreenshots \
        -parallel-testing-enabled NO \
        -testLanguage en -testRegion US \
        -derivedDataPath TroveiOS/.derivedData \
        -resultBundlePath "$result" \
        CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="-" \
        -skipPackagePluginValidation \
        -skipMacroValidation \
        | xcbeautify
    action=test-without-building

    xcrun xcresulttool export attachments --path "$result" --output-path "$work/$model"
    for name in "${names[@]}"; do
        file="$(jq --exit-status --raw-output --arg name "$name" '
            [.[].attachments[] | select(.suggestedHumanReadableName | startswith($name + "_")) | .exportedFileName]
            | if length == 1 then .[0] else error("Expected one capture named " + $name) end' "$work/$model/manifest.json")"
        image="$work/images/$model-$name.jpg"
        # App Store Connect rejects images with an alpha channel.
        sips --setProperty format jpeg --setProperty formatOptions 100 "$work/$model/$file" --out "$image" > /dev/null
        actual="$(sips --getProperty pixelWidth --getProperty pixelHeight "$image" | awk '/pixel(Width|Height)/ { print $2 }' | paste -sd ' ' -)"
        if [ "$actual" != "$size" ]; then
            echo "Expected a $size capture of $name on $model (found: $actual)." >&2
            exit 1
        fi
    done

    xcrun simctl delete "$simulator"
    simulator=""
    stop_stack
done

# Replaces the reviewed images only after every capture succeeded.
rm -rf "$output"
mkdir -p "$(dirname "$output")"
mv "$work/images" "$output"
echo "Review every image before committing it: $output"
