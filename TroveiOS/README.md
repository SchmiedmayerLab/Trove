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
setup, withdrawal and participant state after relaunch. The native launcher binds
publication receipts to the checked-in validator manifest. Without
`TROVE_UI_TEST_BILINGUAL=1`, the synthetic study has no Questionnaires and the server
has no validator endpoint, so publishing a Questionnaire fails closed. The scenario
does not establish FHIR validation; the separate validator and receiver checks cover it.

With `TROVE_UI_TEST_BILINGUAL=1`, the launcher passes the pinned validator to the
server and the seed adds the bilingual Questionnaire with a daily schedule and with
English and German approved. The journey then completes one task in German and one
in English with the follow-up question enabled, and compares the linkIds and answer
codes that both languages offer. It attaches a screenshot of the first question and
runs the XCTest accessibility audit on that screen in each language. It also checks the order of the elements in the accessibility tree of
the consent, task and questionnaire screens.
The simulator audit excludes the contrast check. CI runs the scenario in this mode with
the validator that [`scripts/start-ui-test-validator.sh`](scripts/start-ui-test-validator.sh)
serves from its prepared assets.
[`scripts/run-bilingual-ui-test.sh`](scripts/run-bilingual-ui-test.sh) starts the
stack, seeds it, runs the journey on a new iPhone 18 Pro simulator with iOS 27.2,
checks the result and the consent receipts, and removes the simulator and the stack:

```sh
export JAVA_HOME=/absolute/path/to/jdk-21
export KEYCLOAK_HOME=/absolute/path/to/keycloak-26.8.2
export FHIR_VALIDATOR_URL=http://127.0.0.1:18080/validate
TROVE_UI_TEST_RESULT=/absolute/path/to/Bilingual.xcresult bash TroveiOS/scripts/run-bilingual-ui-test.sh
```

Serve the validator image built as described in the
[validator README](../TroveInfrastructure/validator/README.md#build) on a loopback
port. Keycloak needs JDK 21. The stack uses the loopback ports 8080, 8180 and 9000, and
`scripts/start-ui-test-validator.sh` uses 18080.

## Questionnaire measurement extraction

Set `TROVE_QUESTIONNAIRE_WRITER_IDENTIFIER_SYSTEM` in the app build configuration to the deployment's absolute identifier namespace for the app bundle ID.
The signed app records its bundle ID, name and release version on responses that declare Observation extraction.
A missing or invalid namespace prevents these responses from being queued.

## Health Data

Health Data sets up the device as a HealthKit source, reviews Health access, starts
Health's per-document approval for the clinical documents that accepted studies
request, and syncs available data. Background capture runs locally under the saved
study collection settings. A foreground sync refreshes them, and so do background
opportunities with network connectivity and the server's content-free refresh
notifications; a refresh that fails keeps the saved settings. The saved settings
remain visible offline, and withdrawal stops collection on this device before
contacting the study. The status reports pending data, changed settings, revoked
sources, a sensor that stopped at an oversized recording, full local storage and data
that could not be processed safely; the last two preserve the saved data.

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

The sleep-session adapter keeps the exact supplied bounds and uploads the session's
`SRSleepSession.identifier` under `<identifierRoot>/NamingSystem/sensorkit-sleep-session`
when it is canonical UUID text; it withholds any other form. It is not included in the deployment sensor list: the
exact managed entitlement and usage-description keys require confirmation for that
sensor. Do not substitute a guessed signing token. The raw and hybrid adapters, including photoplethysmogram,
are not part of the default deployment sensor list either; a deployment adds them
together with its approved entitlement and usage descriptions.

Apple documents the managed entitlement and usage descriptions in
[Configuring your project for sensor reading](https://developer.apple.com/documentation/sensorkit/configuring-your-project-for-sensor-reading).
Simulator tests do not establish managed signing, physical-device authorization,
background scheduling, retention availability or successful research deployment.

## Collection after an enrollment ends

A sample, workout or sleep stage can reach HealthKit after its enrollment ended, and
SensorKit releases a recording only after a holding period. The app therefore keeps
reading the accepted windows of an ended enrollment until it learns that the study
closed data collection or that the participant withdrew. It records no sensor and
asks for no access for an ended enrollment, and it sets up no source on a device that
only has ended enrollments. A HealthKit type whose access was never requested is
skipped and stays pending, because HealthKit would answer with no samples.
