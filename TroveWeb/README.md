<!--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT
-->

# Web

The researcher-facing portal. Researchers define studies by specifying metadata, participant criteria, and app components; those definitions then configure the participant app.

<picture><source media="(prefers-color-scheme: dark)" srcset="../docs/images/web/study-details~dark.png"><img src="../docs/images/web/study-details.png" alt="Study details and participant preview"></picture>

See the [platform tour](../docs/Platform-Tour.md) for current web and mobile
screens, and the [capture guide](../docs/images/README.md) to reproduce them.

## Getting started

1. Install the dependencies: `npm install`
2. Copy the environment file: `cp .env.example .env`
3. Start the API server and Keycloak from [`TroveInfrastructure/docker`](../TroveInfrastructure/docker)
4. Start the development server: `npm run dev`

Use Node.js 26, matching the container, workflows, and shared verification command.
TypeScript 7 supplies `tsc`; the `typescript` dependency aliases the official
TypeScript 6 compatibility package, whose compiler API OpenAPI generation and typed
ESLint use.

TanStack Table stays on version 8, the version Grove's `DataTable` column
definitions use. The Grove design-system Zod override makes Grove's form helpers
use the app's Zod package, so form inference and typed lint see one schema type
graph. The version-scoped `glob` and `minimatch` overrides select patched releases
for the lint and coverage tools; `eslint-plugin-import-x` 4.18.1 and later work with
minimatch 11. Check generation, typed lint, build, tests and the dependency
vulnerability check together when changing these dependencies.

## Health collection authoring

Study configuration → Health collection edits the draft's collection requirements
through the shared API with the revision that populated the form. Concurrent edits
are rejected without replacing unsaved values. Saving a draft does not change an
accepted participant scope; publish and obtain acceptance of the new version.

The editor offers the HealthKit and SensorKit outputs listed by the server's
`/collection-capabilities` endpoint, plus the measurements of each approved wearable
service registration returned for the study. Each selected source stream has an
independent window from participant acceptance, a Gregorian calendar lookback (six
months initially), a fixed start, or all available history. Interval records such as
sleep sessions and complete workouts are included whole when they overlap their
window; the form and scope summary disclose that they may extend outside it.
Choose an explicit IANA time zone for lookbacks and an optional exclusive end.
Fixed times use UTC strings, preserving the API's six fractional-second digits
through unrelated edits. Relative dates resolve once at acceptance on the server.
Unsupported settings remain unchanged and cannot be saved through this editor.

Workout location routes are a separate opt-in. Outputs carrying an original source
recording are selected separately from structured summaries. Clinical records are
selected by when HealthKit downloaded them; CDA documents by the dates their creator
assigned, and participants review each document in HealthKit. Where an output needs
companion outputs from the same source, the form names them; each must be selected
explicitly and is not granted implicitly. Native health-data components remain
separate app configuration; adding a component does not authorize server collection.

The same page sets whether study data includes device unit identifiers, such as serial
numbers and names a person gave a device. It is off by default and is published with
the revision; see
[device unit identifiers](../TroveServer/README.md#device-unit-identifiers).

The browser regressions in `e2e/collection-authoring.spec.ts` use the real authenticated
API to verify save/reload, exact date retention, invalid input, and stale revisions.
They exercise draft authoring, not publication or native data acquisition.

## Study results

Results loads one authorized page on request, with current measurement versions
selected by default. Researchers need the `data-reader`, `data-exporter` or
`principal-investigator` grant on the study; administrator or audit access alone is
insufficient. The server independently authorizes and audits each disclosure.

Choose history to include superseded versions without treating them as additional
measurements. Next page follows the server's opaque cursor. Start from the first
page after eligibility changes or to include newly attributed historical records.
These pages are a live view, not a frozen final dataset or a clinical chart.

Each download decodes the returned derived FHIR Bundle directly to bytes, retaining
exact numeric values, source facts and study-specific derivation Provenance. Pages
are held only in the mounted view, outside the shared query cache. Changing study,
version mode or page size clears the results; starting another request clears the
previous page, and cancellation cannot restore it. Session termination unmounts
the view through the existing authentication boundary. Downloads already saved by
the researcher remain governed study data.

External original recordings have a separate **Save recording** action, which needs the
`data-exporter` or `principal-investigator` grant. It requests the
generated, authenticated study-recording endpoint for the selected grant and
version view; attachment URLs cannot redirect credentials to other endpoints.
The server verifies the original recording before disclosure. The browser checks
the `application/octet-stream` transport, the original media type declared in
`X-Recording-Content-Type` and the exact attachment byte count without parsing or
rewriting the payload. The closed recording-format/media registry permits CSV,
native and provider JSON, binary PPG, FHIR JSON (preserving its declared FHIR
version parameter), CDA XML, and clinical record attachments under the media type
their source declared; unknown or mismatched representations fail. Files
receive a safe media-derived suffix and are downloaded without inline previews.
FHIR downloads retain the original numeric tokens even when the page inspects
attachment metadata.

Where the browser exposes the File System Access save picker, source bytes stream
to a temporary destination with backpressure; the destination is committed only
after the complete expected payload arrives. This requires a secure context and
a user-initiated save. Other browsers use an explicitly bounded 64 MiB payload
fallback. This is a browser implementation capacity limit, independent of study
collection and server download limits; fallback buffering and Blob creation can
use more memory than the payload itself. For larger recordings, use the
[Trove CLI](../TroveAPI/CLI.md) or a browser exposing the streaming save picker.
The page reports this limit before downloading and never offers a truncated file.

Changing the page, study, version mode or session cancels pending recording work;
the user can also cancel explicitly. A session change while the save picker is
open cannot transfer the request to the replacement account. Cancellation aborts
an unfinished destination, but cannot retract a file already committed or
handed to the browser's download manager. Unit tests cover stream backpressure,
size mismatches, cancellation, session replacement and fallback capacity; native
save-picker and operating-system disk behavior require browser verification.

Pages count records and do not split workout segments. A page capacity refusal
offers smaller page sizes; it never offers a partial download.

## Container transport

The image defaults to `APP_ENVIRONMENT=production` and serves HTTPS on port 8080.
Mount the PEM certificate chain and unencrypted private key read-only at
`/run/secrets/https/tls.crt` and `/run/secrets/https/tls.key`. Missing or invalid
identity files prevent startup; HTTP does not serve dashboard content. Nginx
reads the files again for new connections and checks them for changes once a
minute. In Kubernetes, the kubelet updates a mounted Secret within about a minute,
so a renewed certificate applies within about two minutes without a restart.
A replacement that does not form a valid pair fails new handshakes until it is corrected.

The local Compose files explicitly select `APP_ENVIRONMENT=development` for HTTP.
Other values are rejected. This does not change Vite's local development server.
Both modes use the same SPA, asset-cache and runtime-configuration rules.

The image runs the mainline Nginx package on the same digest-pinned Wolfi base as
the server image. The container uses one Nginx worker as the unprivileged UID/GID
101 and a read-only root filesystem in Kubernetes and Compose. Its only writable
volume is a 16 MiB in-memory cache at `/var/cache/nginx`, holding the PID,
runtime settings and temporary files.
The application assets and Nginx configuration remain read-only.

Frontend request logs are disabled because URLs may contain authentication codes
or participant identifiers. Startup diagnostics remain available; deployed ingress
logs retain only the configured allowlisted operational fields.

CI builds the image and runs `TroveInfrastructure/tools/verify_web_image.py` against
it. The same local check requires Docker, Node.js 26, and the pinned Python tooling
dependencies:

```bash
docker build -f TroveWeb/Dockerfile -t trove-web:local .
python3 -m venv .build/web-tooling
.build/web-tooling/bin/pip install --require-hashes -r TroveInfrastructure/tools/requirements.txt
.build/web-tooling/bin/python TroveInfrastructure/tools/verify_web_image.py --image trove-web:local
```

Run these commands from the repository root. The verifier owns and removes its
containers, network and synthetic certificates; its evidence directory contains
only logs and a result summary. This is not live-cluster or release acceptance.

## Development preview

`VITE_DEVELOPMENT_PREVIEW=true` in the runtime configuration shows a notice at the
bottom of every routed page, including routed error pages, that the instance is a
development preview whose data may be reset. Screen readers reach it before the page
content. The root error screen, shown when the application itself fails, has no notice. It defaults to `false`, and other values prevent the container from starting.
Only the [`aws-dev` overlay](../TroveInfrastructure/apps/aws-dev/kustomization.yaml) sets it.

## Keycloak theme

The Keycloak sign-in pages use the dashboard's styles. [`scripts/keycloak-theme.ts`](scripts/keycloak-theme.ts) takes the class names of the Grove components that the dashboard renders and compiles [`src/styles/keycloak-theme.css`](src/styles/keycloak-theme.css) with the dashboard's Tailwind configuration and colors into the [theme](../TroveInfrastructure/infrastructure/base/keycloak/theme). After a change to the colors, Tailwind, Grove or the theme's templates, regenerate it:

```bash
npm run build:keycloak-theme
```

`npm run check:keycloak-theme`, part of the web checks, fails while the committed theme differs. The end-to-end test [`e2e/keycloak-theme.spec.ts`](e2e/keycloak-theme.spec.ts) compares the computed styles of the Keycloak sign-in page with the dashboard's sign-in page and Grove components in both appearances.

## API client

The TypeScript client is generated from the shared contract at [`TroveAPI/openapi.yaml`](../TroveAPI/openapi.yaml). Regenerate it after the contract changes:

```bash
npm run generate:api
```

Handwritten client boundaries live outside the generated directory. HTTP failures
become `ApiError` values using the response status, not a status supplied in the
response body. Only string problem titles and details are accepted. Network and
cancellation errors retain their original identity because no HTTP response exists.

The access-token provider owns a request session. Replacing or removing the
provider cancels its requests; pending refreshes and late JSON results cannot be
adopted by the replacement session. Concurrent requests share a refresh within
that session, while cancelling one request does not cancel the others. API
requests are restricted to the configured origin and reject redirects. Register
or clear the provider at authentication boundaries rather than overriding the
client's fetch configuration; tests mock the underlying network transport.
Cancellation cannot undo a mutation already accepted by the server; it is not
permission to replay that mutation automatically after signing in again.

`AuthProvider` owns session closure and cache clearing. Logout, refresh failure,
malformed identity claims, or a changed issuer, subject, audience or realm role
closes the dashboard before continuing. Late Keycloak refresh callbacks
cannot reopen that lifetime. Continuing uses a fresh page so router state is
not reused across authority changes; ordinary token renewal keeps the current
session and updates display claims. Logout uses Keycloak's POST flow, while local
credentials and UI access are closed even if navigation fails. This does not
claim that the identity provider completed logout while it was unreachable.

The dashboard takes the caller's group role from the group response and the caller's
study grants from the study list. The server authorizes every protected operation:
audit access needs the `audit-reader` or `principal-investigator` grant or the
administrator role in the study's team; editing and publishing the study, its
invitation codes and its language approvals need the `study-editor` or
`principal-investigator` grant or the administrator role; the enrollment list needs a
data grant. For a caller without edit access to the study, the dashboard shows the edit
pages read-only and hides the edit links, component actions, invitation codes and the
publish button.
