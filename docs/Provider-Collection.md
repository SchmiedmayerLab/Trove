<!--
This source file is part of the Trove open-source project

SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)

SPDX-License-Identifier: MIT
-->

# Provider collection

Provider collection uses deployment-approved registrations and participant-linked accounts. A registration declares its controller, region, OAuth client, approved HTTPS callbacks, source tokens and scopes. A study selects the exact registration, source token and output profile. Linking an account does not authorize collection by itself: the worker also checks accepted study requirements and current enrollment authority.

The runtime qualifies the Withings numeric `getmeas` client. The capability endpoint intersects approved registration tokens with this implemented acquisition client and the converter's exact output profiles. Oura and Google authorization clients do not by themselves qualify their clinical endpoints. Do not approve a registration for a source whose native identity, time coordinates, selected fields and query coverage have not been qualified.

## Deployment configuration

Set `PROVIDER_CONFIGURATION_FILE` and `PROVIDER_SECRETS_FILE` together to absolute, operator-managed files. Without both settings, participant linking is unavailable, and provider capability and participant connection lists are empty; the app then offers no wearable services. Invalid configuration fails explicitly; startup never invents a vault key, subject namespace or converter identity.

The public configuration is version 1 and contains:

- `workerIssuer` and `workerClientID`: the deployment's authenticated worker identity used in audit records.
- `acquisitionFacts`: explicit `applicationName`, `bundleIdentifier`, `version`, `operatingSystemVersion`; optional `build`, `operatingSystemName`, `operatingSystemBuild`, `productType`, `model`, and `manufacturer`. These describe the actual converter and host, not an upstream recording device. Each page retains its facts across retries.
- `minimumDispatchIntervalSeconds`: an optional whole-second collection-dispatch interval from 1 through 3,600, default 5. Each dispatch sends at most one collection request. See [scheduling and capacity](#scheduling-and-capacity).
- `registrations`: up to 128 entries, each containing `configuration` and an explicit `approved` boolean. A configuration contains `id`, `provider`, `displayName`, `controller`, `region`, `clientID`, `redirects` (`id` and HTTPS `uri`), `scopes`, `sourceTokens`, and `supportsPKCE`. Setting `approved` to `false` deletes the stored participant tokens of the registration at the next start. When the audit event of this deletion cannot be written, nothing is deleted and the whole server does not start. Removing an entry from the file does not revoke it.
- `ouraGlobalScope`, when Oura source qualification is enabled: an immutable deployment-owned identifier `system` and `value`. It must remain stable across accounts and registrations; it is not a provider-owned identifier URI.

The secret document has this shape; the placeholders must be replaced with operator-provisioned values:

```json
{
  "version": 1,
  "currentKeyID": "vault-key-1",
  "keys": [
    { "id": "vault-key-1", "keyBase64": "<canonical Base64 of 32 random bytes>" }
  ],
  "applications": [
    { "registrationID": "<approved registration UUID>", "clientSecret": "<provider application secret>" }
  ]
}
```

The secret file must be a bounded regular file owned by root or the server user, without group-write or any other-user permissions. An operator-mounted read-only group-readable secret is supported. Vault keys encrypt participant credentials and account binding; they are separate from source-identifier keys. Retain prior decryption keys during rotation until their retained ciphertext has been handled. Missing keys never cause automatic replacement identities.

## Current data and history

Each connection has one change feed. It asks Withings for everything [created or modified](https://developer.withings.com/api-reference/#operation/measure-getmeas) after a provider time, in one request for all consented measures. A measurement that an offline device uploads later, a manual entry with an earlier date and a corrected value all arrive this way. The feed runs every 15 minutes. Each pass repeats the last day of the previous one, which covers clock differences and late commits at Withings; versions that are already accepted are recognized and not stored again.

The feed carries the measurement windows of the current consents. When a window is added, the server also plans its history: everything Withings had stored before the feed carried it. History is requested by measurement time, starting with the whole missing range. If the answer is not complete, nothing of it is used and the range is divided in half, newer half first, until every answer is complete. The range reaches one year past the present, because a device whose clock is ahead can have stored a later date. A study that collects all available history starts at 1970-01-01, the first date Withings can express. The consented window itself does not change.

A window that loses its last consent is dropped from the feed. If a later consent covers it again, its history is requested again.

A changed value is a new version of the same source record, and study data and exports use the current version. The one exception is described under [limits](#limits).

## Scheduling and capacity

After application boot, a cancellable worker performs one bounded request at a time. A provider-wide dispatch budget is persisted, so separate server instances share it. Every fourth dispatch offers history first and the others offer current data first; a dispatch without work of its kind takes the other. Overdue feeds run oldest first, so when there are more connections than the budget serves, the interval between two passes grows equally for all of them. The next page of a pass must be requested within ten minutes, or the pass starts again. A pass of several pages therefore goes before the waiting feeds on every second dispatch; on half of these, history goes first while it is loading. On the other dispatches the pass takes its turn among the waiting feeds. In its first two hours it also goes first there once five minutes of the ten remain. An account that always reports another page therefore delays the other accounts and cannot stop them. An ordinary pass that takes more than two hours can start again while the budget is exhausted.

With the default `minimumDispatchIntervalSeconds` of 5 there are at most 12 dispatches per minute. While history is loading, at most nine of them serve current data, which is one pass every 15 minutes for up to 135 connections. While a few accounts with endless passes take every dispatch they are offered first, six dispatches per minute remain for the other feeds, which is up to 90 connections; many such accounts leave fewer. With the smallest setting of 1 the upper bound is 675 connections. All workers of a provider share this budget, so more server instances do not raise these numbers. A worker looks for work once a second and handles one request at a time. The time between two dispatches is therefore up to a second longer than the setting, and slow answers, passes of several pages and large pages lower the numbers further. More connections are still served, at a longer interval. Withings allows [120 requests per minute](https://developer.withings.com/developer-guide/v3/integration-guide/public-health-data-api/data-api/notifications/notification-overview) for an application.

## Failures and recovery

Failures are kept with the feed or the history range that failed. Each retries after one minute, doubling up to one hour, and no failure ends the attempts. A failing range does not hold back other ranges or current data. A provider's own retry time can extend the delay to at most one day. A rate limit also pauses the other connections of the provider, for one minute or for the provider's own retry time up to one hour. An unknown error is reported as a failure, never as a temporary one. When a link ends because its token is refused, the participant has to authorize again; the feed then continues from its last start, so the time without access leaves no gap.

A page is stored before its records are accepted. After a restart it is finished from storage, also without credentials. The next page of a pass is requested once, within ten minutes after the previous one was fetched. In every other case the pass begins again at its first page with the same start. A pass moves the start of the next one only in the transaction that completes it. One token refresh per connection runs at a time. It is recorded before its request, and a new token is stored before it is used. When the answer to a refresh is lost, the server keeps the stored token and sends the refresh again; Withings [accepts the previous token](https://support.withings.com/hc/en-us/articles/360018514178) until the new access token is used, or for eight hours.

Only a refresh can end a link. A refused data request makes the next attempt refresh the token first. A refused refresh ends the link when another link of the same registration was refreshed after the refusal was first seen. Withings does not document every refusal, so an answer that the server cannot read counts as one after three days without a success. Timeouts, HTTP 429 and 5xx answers and Withings 522 and 601 never count. A wrong client secret, a blocked network or a changed answer format affects every link, so no link ends, and all continue once it is repaired. When only one link exists, or all fail, the link is kept and retried; after three days without a success the app also offers to authorize again. The app offers the same when Withings has refused every data request for three days, even if refreshes succeed; the next accepted page ends that offer.

Operators should watch for the warning `Provider token refresh failed`. It names the registration, the connection and the failure: `lost`, `refused` or `unrecognized`. The same warning for many connections of one registration points to the client secret, the network or the provider. `Provider link ended` reports a link that the participant has to authorize again. Neither contains the provider's answer.

Ingestion verifies the registration, participant, connection generation, source, consent and lease again before any custody write. Only a measurement inside a consented window can fail a page; the rest of the account is excluded by its date alone. A consented measure group that the Grove converter cannot carry, entirely or in part, does not fail the page. The group's record, when there is one, is staged as usual, and an omission is retained with its reasons, the group's opaque source identity and the current demands whose windows contain it. The same applies to a measurement dated further ahead than collection can wait for, and to an accepted measurement that Withings later reports as deleted or no longer attributed to the person.

Current study grants can reuse accepted custody from the same participant, logical source and verified provider account across registrations. This preserves the original record and Provenance, rechecks each current consent, and requires no upstream credentials or duplicate upload.

## End of an enrollment

Measurements covered by the accepted study settings are collected until the study closes its data collection, also after the enrollment ended, so that a device that was offline can still deliver it and a corrected value reaches every study whose window covers it. Nothing measured after the end is collected. The feed keeps running every 15 minutes after the enrollment ended. After the study closes its data collection, nothing more is requested for it, and nothing that arrives after the close is accepted, from any source. What Withings stored after the last pass before the closure is therefore not collected. This is 15 minutes when the feed runs on schedule, and longer while it backs off after failures or under load.

After a withdrawal nothing is collected, whether or not the study is still open. Stored bytes that were not accepted yet and that no other consent covers are deleted. Disconnecting the account and revoking the registration also stop collection at once. When the participant connects the same account again before the study closes its data collection, the feed continues from its last start, so measurements from the time in between are also collected.

## Lifetime of a connection

A linked account stays linked until the participant disconnects it. Closing a study, ending an enrollment and withdrawing do not end the link. While no study collects from an account, the server requests no data from the provider and keeps the encrypted tokens. It checks once a day whether a consented window has begun. A new consent makes the feed due at once. The app tells participants how long the account stays connected and that the server reads data only for their studies.

A study that starts later uses the same connection without another sign-in. It receives data only for its own consented windows. Its history covers everything Withings had stored for those windows, including the time in which nothing was collected.

The stored tokens are deleted in the same transaction as each of these events: the participant disconnects, the operator revokes the registration, or a refused refresh ends the link as described in [failures and recovery](#failures-and-recovery). After a revocation or a refusal, the app shows that the authorization needs to be renewed. Withings documents a [refresh token lifetime of one year](https://developer.withings.com/llms.md), and each refresh issues a new token. The server therefore refreshes the token of an unused link every 75 to 105 days, at a random time in that range, without requesting data. A failed renewal is repeated after an hour.

Deleting tokens preserves the account binding, centrally provisioned source identity and accepted events. Relinking the same verified account reuses its stable identity; a different account receives a distinct account pseudonym. Separate registrations for the same participant and provider share the logical source namespace while retaining independent registration authority, feeds and study grants.

## Reported status

- `acceptedThrough` is the provider time up to which everything stored or changed is accepted for the current consents, counted from when the feed carried each window.
- `history` tells whether the data from before is `loading`, `complete` or `failing`. While the participant has to connect or authorize again, `loading` and `failing` are omitted.
- `connectionAttempt` is the last outcome of the feed and its next attempt.

The first two do not prove that every expected sample exists. For a study that closed its data collection, researchers see what was delivered and no progress or connection failure.

## Limits

- Withings pages a feed by offset. If a group is deleted between two pages, another one can be skipped.
- A feed page that cannot be processed stops current data for the whole connection until the cause is resolved. The failure is reported, and history continues.
- An answer with more than 1,024 groups is not used. A history range is then divided, but a feed request cannot be, because Withings documents no end bound for it. The feed keeps failing until Withings answers with smaller pages.
- More groups within one second than one answer holds cannot be requested completely. That history range keeps failing. Requests are one second wider than their range on each side, so the ranges next to it fail as well when they are only one second long.
- A device whose clock is more than a year ahead when a window is added can have stored measurements that are neither requested nor recorded.
- An accepted measurement that is deleted at Withings or assigned to another person is not retracted. When Withings reports the change, it is recorded as an omission.
- A correction that moves a measurement outside every consented window leaves the earlier version in place.
- If a study has closed its data collection and a record is then corrected for another study, the closed study no longer selects that record in its current data. Its history mode still shows the earlier version.

## Verification

Run the provider integration, recovery and precision tests with the server's documented test setup:

```sh
cd TroveServer
swift test --build-system native --jobs 2 --force-resolved-versions --no-parallel \
  --filter 'Provider.*Tests|WithingsChangeFeedTests|ClinicalMeasurementPrecisionTests|FHIRMeasurementInstantTests'
```

Synthetic HTTP and validator boundaries test durable staging, restart, consent and exact identity without accessing live accounts. Official FHIR fixture validation, real PostgreSQL concurrency, live endpoint qualification and operational acceptance are distinct evidence. A converter fixture passing validation does not establish upstream query completeness, corrections or deletion semantics.
