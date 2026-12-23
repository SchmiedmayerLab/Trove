<!--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT
-->

# iOS

The participant-facing app. It fetches the study definitions authored in the web portal and renders them as informational screens, questionnaires, and HealthKit data-collection flows, using the generated `TroveAPIClient` from [`TroveAPI/`](../TroveAPI) and the Grove UI and data modules.

## Getting started

See the [platform tour](../docs/Platform-Tour.md#participant-app) for current
RocketSim captures of study discovery, eligibility and consent, in light and dark
appearance. The [capture guide](../docs/images/README.md#mobile-captures) describes
the synthetic fixture and reproduction steps.

Open `Trove.xcodeproj` in Xcode 27.2 and run the `Trove` scheme. The Swift package dependencies resolve on the first build.
The `Trove-UnitTests` scheme runs the unit tests; `Trove` also contains the UI tests.
[Build and Test](../.github/workflows/build-and-test.yml) runs both on an iPhone 18 Pro
simulator with iOS 27.2, after [`scripts/check-xcode.sh`](../scripts/check-xcode.sh) confirms Xcode 27.2 (27B52).

## Native UI Test Boundary

The real-stack UI scenario exercises sign-in, enrollment, revised consent, device
setup, withdrawal and participant state after relaunch. Its synthetic study has no
Questionnaires. The native launcher binds publication receipts to the checked-in
validator manifest, but deliberately leaves the validator endpoint unconfigured.
Adding a Questionnaire therefore requires a real pinned worker; it must fail
closed without one. This scenario does not establish FHIR validation or clinical
event admission. The separate validator and receiver checks cover those paths.

## Health Data

Health Data sets up the device as a HealthKit source, reviews Health access, starts
Health's per-document approval for the clinical documents that accepted studies
request, and syncs available data. Background capture runs locally under the saved
study collection settings; a foreground sync refreshes them once. The saved settings
remain visible offline, and withdrawal stops collection on this device before
contacting the study. The status reports pending data, changed settings, revoked
sources, full local storage and data that could not be processed safely; the last
two preserve the saved data.

## Wearable service authorization

Health Data lists deployment-approved wearable services and participant connection
status. A connection uses a server-created, expiring authorization intent; the app
opens the provider in the system authentication browser and returns its code and
state to Trove using the same captured participant session. Provider access and
refresh tokens remain on the server. Account changes, cancelled browser sessions,
expired intents and callbacks outside the approved HTTPS location cannot complete
an authorization under a replacement session.

The app uses the system HTTPS callback API. A deployment enabling provider linking
must configure all of the following together:

- Register the exact HTTPS callback URI with the provider and in the approved
  Trove provider registration. Use a dedicated path without query or fragment.
- Set `TROVE_PROVIDER_REDIRECT_URI` to that URI and
  `TROVE_PROVIDER_AUTH_DOMAIN` to its host in the app's build configuration.
- Select `CODE_SIGN_ENTITLEMENTS=TroveProvider.entitlements` and sign with a
  provisioning profile supporting Associated Domains. This configuration includes
  the native HealthKit and SensorKit entitlements as well as the provider callback domain.
- Host the `apple-app-site-association` file on that domain with a `webcredentials`
  association for the signed application's team and bundle identifier
  (`org.troveplatform.app` by default). The app and association file must use the
  same signing identity and domain.

Keep the callback path free of analytics, referrer forwarding and query-string
access logging. If served as a browser fallback, return a minimal page without
embedding the code or state and use `Cache-Control: no-store` and
`Referrer-Policy: no-referrer`.

Without a configured callback, the app explains why connecting a new wearable
service is unavailable; it still exposes the connection status and disconnect
controls supported by the server. Provider connection availability is separate
from consent: only the exact registration, source stream and output profiles in
accepted study settings authorize acquisition. Native simulator checks verify
callback parsing and session fencing; deployment association and real provider
credential exchange require their configured integration checks.


## SensorKit deployment

Native SensorKit acquisition uses the same participant journal and delivery queue
as HealthKit. A capture pass stages a bounded batch and its immutable source facts
before acknowledging the native cursor. Recording restarts follow the locally
retained study authority; local withdrawal stops recording before another capture
pass. Background processing is an opportunity supplied by iOS, not a guarantee of
continuous collection or access to data outside SensorKit's retention window.

SensorKit is disabled in the default build configuration. Before enabling it:

- Obtain Apple's managed sensor-reader entitlement and a matching provisioning
  profile for the research deployment. The base and provider-enabled entitlement
  files include `on-wrist`, `visits`, `messages-usage` and `phone-usage`.
- Set `TROVE_SENSORKIT_ENABLED=YES` and `TROVE_SENSORKIT_PRIVACY_POLICY_URL` to the
  deployment's HTTPS research privacy policy. Missing or invalid settings leave
  SensorKit disabled before any reader is created.
- Keep `TroveSensorKitSources`, the signed entitlement array and the per-sensor
  `NSSensorKitUsageDetail` descriptions aligned with the deployment's approved
  sensor selection. Study consent still controls each source and output separately.

The sleep-session adapter retains the native identifier and exact supplied bounds,
but it is not included in the deployment sensor list: the exact managed entitlement
and usage-description keys require confirmation for that sensor. Do not substitute
a guessed signing token. The raw and hybrid adapters, including photoplethysmogram,
are not part of the default deployment sensor list either; a deployment adds them
together with its approved entitlement and usage descriptions.

Apple documents the managed entitlement and usage descriptions in
[Configuring your project for sensor reading](https://developer.apple.com/documentation/sensorkit/configuring-your-project-for-sensor-reading).
Simulator tests do not establish managed signing, physical-device authorization,
background scheduling, retention availability or successful research deployment.

## Release build configuration

Debug builds connect to the local stack. Release builds connect to the host in the
`TROVE_HOSTNAME` build setting, over HTTPS with the API under `/api/v0` and the
participant realm under `/auth/realms/trove`. A deployment sets its own hostname
when it builds the app; `TroveInfo.plist` carries the value into the signed app.

## TestFlight distribution

[iOS Distribution](../.github/workflows/ios-distribution.yml) is started by hand on
`main` and runs one operation of the [Fastfile](fastlane/Fastfile):

| Operation | Result |
| --- | --- |
| `rehearsal` | Archives, signs, exports and inspects the app without uploading it. |
| `testflight` | Also uploads the build, waits for Apple's processing and assigns it to the internal group. |
| `screenshots` | Captures the App Store screenshots with synthetic data as a workflow artifact. |
| `upload-metadata` | Uploads the text in `fastlane/metadata` to the App Store listing. |
| `upload-screenshots` | Uploads the reviewed images committed in `fastlane/screenshots`. |

Starting a run needs write access. Before a job can read signing or upload
credentials, the release gate requires successful checks on that exact commit, and a
reviewer of the `testflight` or `app-store-listing` environment approves the job. The
run summary shows the reviewer the commit, version, build number and hostname. After
the build it records the Xcode version, the entitlements, the SHA-256 digest of the
uploaded file and Apple's processing result.

Run a rehearsal before the first upload and after a change to signing, entitlements or
the Xcode version. The app version is `MARKETING_VERSION` in the project. The build
number is the number of the workflow run.

Distributed builds have SensorKit disabled and omit its entitlement. They are marked
for internal testing only, so Apple refuses them for external testers and the App Store.
No operation submits anything for review.

### Failed uploads

- If the job fails before the upload, fix the cause and start a new run.
- If Apple rejects the upload or its processing fails, start a new run instead of
  repeating the failed job. The new run has a new build number; Apple does not accept
  a number twice.
- If the wait for processing times out, look up the build number in App Store Connect
  first. Assign a processed build to the group there, or start a new run.
- Expire a faulty build in App Store Connect before distributing its replacement.

### External testing and App Store review

External TestFlight groups and the App Store need a separate approval and a build
without the internal-testing mark. External testing also needs a beta description, a
feedback address, review contact details, a demo account and Apple's beta review. The
App Store also needs a privacy policy URL, the privacy answers, an age rating,
screenshots and App Review.

### Local use

Install fastlane, xcbeautify, `openjdk@21` and the selected Xcode with its simulators.
From `TroveiOS`:

```sh
fastlane screenshots
fastlane archive build_number:1 hostname:study.example.org
```

`screenshots` builds the server and starts its own stack on ports 8080, 8180 and 9000.
It captures on an iPhone 18 Pro Max and an iPad Pro 13-inch (M5) with iOS 27.2 and
refuses other image sizes. `archive` needs the distribution certificate and the App
Store profile of `org.troveplatform.app` on the Mac.

## HealthKit collection after an enrollment ends

Collection under a retained plan stops at the enrollment's end, also offline. A
sleep or workout session that overlaps the last accepted window can still be
finalized in HealthKit afterwards. When the participant synchronizes in the
foreground with a reachable server, the app requests a short-lived instruction
for each such closed window, runs its bounded query, and reports completion. It
never does so in the background or from the ended plan alone. If the lease expires,
the server is unreachable or local storage is full, the sweep keeps its position
and continues at the next synchronization. A HealthKit type whose read access was
never requested is not swept, because HealthKit would answer with no samples.
