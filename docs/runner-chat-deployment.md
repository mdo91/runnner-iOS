# Runner chat deployment and validation

This runbook describes the source configuration and release checks. It does not record a deployed revision or establish that a release has been published. Keep operator accounts, credentials, private test artifacts and deployment receipts outside this public repository.

## Architecture

The iOS app sends consented chat requests to `backend/chat`. Each send and retry requires Firebase App Check and a verified Apple subscription. No Runner login is required. Firebase user authentication remains available for deleting legacy chat receipts. The chat service stores receipts and quota records in its separate Firestore project.

The service exposes public liveness at `GET /health`, streaming replies at `POST /v1/chat/messages`, and authenticated cleanup at `DELETE /v1/chat/data`. The message and cleanup routes enforce application authentication even when Cloud Run permits unauthenticated network access. Use `/health` for Cloud Run health checks.

## Pro access and deletion

`POST /v1/chat/messages` retains the JSON body and streaming format. Send `X-Firebase-AppCheck`, `X-Runner-Transaction` (StoreKit’s signed transaction JWS) and `X-Runner-Deletion-Key` (a random UUID v4 created per local owner and installation, saved in device-only Keychain before sending). Never log these headers or send them to the AI provider.

Apple’s [server library](https://github.com/apple/app-store-server-library-node) verifies the signature and [subscription status](https://developer.apple.com/documentation/appstoreserverapi/get-all-subscription-statuses) for `com.run.mdo.analyze.track.pro.monthly` or `com.run.mdo.analyze.track.pro.annual`. Active subscriptions and verified billing grace qualify. The backend hashes the verified app transaction ID with the bundle and environment to share a single allowance across devices.

Each Pro user gets 40 started answers per UTC day, with no monthly override. The service allows two attempts per minute and one concurrent generation. Failed attempts before generation release their slot. Volume from Coach guest drafts is tracked separately. The existing shared service budget is $180 per accounting cycle. Sandbox spending is isolated from production spending.

| HTTP | Code | Client behavior |
| --- | --- | --- |
| 403 | PRO_REQUIRED | Check StoreKit and show the offer if Pro is inactive. |
| 429 | DAILY_LIMIT | Display the next midnight UTC from `error.resetAt` in local time. |
| 429 | RATE_LIMIT | Wait briefly before retrying. |
| 429 | BUDGET | Show a service availability message. |
| 503 | VERIFICATION_UNAVAILABLE | Retry verification later without prompting to purchase again. |

`DELETE /v1/chat/data` needs App Check and the deletion key, even after expiry. Queue offline deletions and rotate the key after queueing. A deleted key cannot replay receipts, delete replies from other installations or reset the daily allowance. Older clients may use App Check and their existing Apple-backed Firebase bearer token for legacy deletion only.

## Configuration and access

Provide these server environment variables through the deployment system:

- `APPLE_ENVIRONMENT` must be `Sandbox` or `Production`, including when generation is disabled. Use a separate sandbox candidate. A service accepts only its configured environment.
- `APPLE_ISSUER_ID`, `APPLE_KEY_ID` and `APPLE_PRIVATE_KEY` are required when Chat is enabled. Inject the raw multiline PEM from a pinned Secret Manager version of your [In-App Purchase key](https://developer.apple.com/documentation/appstoreserverapi/creating-api-keys-to-authorize-api-requests). Keep the key off devices, out of images and out of source control. The image includes only the public [Apple Root CA G3](https://www.apple.com/certificateauthority/AppleRootCA-G3.cer) in `certs/`. Allow outbound Apple status and certificate revocation checks.
- `GOOGLE_CLOUD_PROJECT`: the separate chat storage project.
- `FIREBASE_PROJECT_ID` and `FIREBASE_APP_ID`: the existing app identity configuration. `src/server.ts` validates these against the intended Runner app.
- `OPENAI_API_KEY`: a dedicated server credential supplied from Secret Manager, required when Chat or Coach AI drafting is enabled. Never place its value in source, the iOS app, images, logs or shell history.
- `CHAT_ENABLED`: `true` enables generation; other values retain liveness and authenticated deletion while generation is disabled.
- `OPENAI_MODEL`: optional; if supplied it must match the pinned `MODEL` in `src/contracts.ts`. Review provider compatibility, accounting and regression tests before changing that constant.
- `BUDGET_CYCLE_START_DAY`: optional application accounting window configuration; confirm it against the service's quota policy.
- `PORT`: supplied by Cloud Run, with a local default in `src/server.ts`.

Use a dedicated runtime service account. Grant it Firestore access in the chat project, access to the specific provider and Apple signing secrets, and only the cross-project identity permission `firebaseauth.users.get` required for revoked-token verification. Enable the Identity Toolkit API in the runtime project as well as the relevant Firebase services in the identity project. Separate build and runtime identities; the runtime does not need build, project-owner or secret-administration permissions.

Configure Firestore TTL on `chatRequests.expiresAt`, `chatUsers.expiresAt` and `chatRetiredKeys.expiresAt`. Receipt expiration is 24 hours and minimal quota/security record expiration is 35 days; TTL deletion is asynchronous. Review database access and retention settings before release.

## Build and automated checks

Use Node.js 22 or newer. From `backend/chat`:

```sh
npm ci
npm test
npm run build
```

The test suite uses isolated substitutes rather than production identities or provider calls. It covers authentication boundaries, consent/schema validation, scope gating, quotas, retry idempotency, stream cancellation and deletion epochs. The Dockerfile builds and prunes development dependencies; its runtime runs as the unprivileged Node user. Docker and cloud source ignores exclude local environment files, dependency caches and logs.

From the repository root, run the localization check and focused iOS checks:

```sh
python3 scripts/compile-localizations.py --check
scripts/test-ui.sh 'platform=iOS Simulator,id=<SIMULATOR_UUID>' \
  -only-testing:RunnerTests/ChatTests \
  -only-testing:RunnerTests/ChatProfileTests \
  -only-testing:RunnerTests/ChatDataDeletionQueueTests \
  -only-testing:RunnerTests/LiveChatModelTests \
  -only-testing:RunnerTests/ProStoreIdentityTests \
  -only-testing:RunnerStoreKitTests \
  -only-testing:RunnerUITests/ProPaywallUITests \
  -only-testing:RunnerUITests/ChatUITests
```

`--runner-fixtures` is a Debug-only app launch option for synthetic workouts and simulated replies. Fixture tests do not establish production Apple authentication, App Attest or provider acceptance. The test runner accepts `RUNNER_RESULTS_DIR` and `RUNNER_DERIVED_DATA` for local artifacts; keep those artifacts outside Git.

## Candidate deployment

Set the `CHAT_*` shell variables below from your private deployment configuration. `CHAT_IMAGE` must name an image in the intended artifact registry. `IDENTITY_PROJECT` and `IDENTITY_APP_ID` must match the identity values checked by `src/server.ts`. Choose an explicit enabled Secret Manager version rather than an unpinned alias.

From `backend/chat`, build the image and deploy a disabled candidate without directing production traffic to it:

```sh
gcloud builds submit --project "$CHAT_PROJECT" --tag "$CHAT_IMAGE" .
gcloud run deploy "$CHAT_SERVICE" \
  --project "$CHAT_PROJECT" --region "$CHAT_REGION" \
  --image "$CHAT_IMAGE" --service-account "$CHAT_RUNTIME_SERVICE_ACCOUNT" \
  --set-env-vars "GOOGLE_CLOUD_PROJECT=$CHAT_PROJECT,FIREBASE_PROJECT_ID=$IDENTITY_PROJECT,FIREBASE_APP_ID=$IDENTITY_APP_ID,APPLE_ENVIRONMENT=Sandbox,APPLE_ISSUER_ID=$APPLE_ISSUER_ID,APPLE_KEY_ID=$APPLE_KEY_ID,CHAT_ENABLED=false" \
  --set-secrets "OPENAI_API_KEY=$CHAT_OPENAI_SECRET:$CHAT_OPENAI_SECRET_VERSION,APPLE_PRIVATE_KEY=$CHAT_APPLE_SECRET:$CHAT_APPLE_SECRET_VERSION" \
  --min-instances 0 --max-instances "$CHAT_MAX_INSTANCES" \
  --timeout 60 --allow-unauthenticated --no-traffic --tag pro-sandbox
```

Verify the candidate URL returns HTTP 200 with `chatReady:false`. After automated checks pass, create an enabled candidate revision with `CHAT_ENABLED=true`, retain zero production traffic, and verify `chatReady:true`. On an enabled candidate, a chat request without App Check must return HTTP 401 with `APP_CHECK_INVALID`, without invoking the provider. Complete any authorized synthetic provider smoke check before routing production traffic. Record image digest, revision and rollback target in private release records.

Keep sandbox usage isolated. The verified Apple environment separates owners, deletion credentials and service budgets. Use a signed device with `CHAT_SANDBOX_API_BASE_URL` set to the sandbox revision and `CHAT_API_BASE_URL` set to production. Only a verified StoreKit purchase selects the messaging endpoint. Deletion uses the environment stored with each credential. Verify an eligible annual trial, monthly purchase, restoration on a second device, expiry and refund. At 39 messages, send simultaneously on two devices and confirm only one more answer can start. Check deletion without Pro and verify other devices keep their receipts. Local Xcode StoreKit transactions cannot validate this server path. Configure a separate Production revision for live purchases. Do not let a client select the verification environment.

Update the app's independent `CHAT_API_BASE_URL` in `ServiceConfig.plist` only when changing the intended chat endpoint. The account/history endpoint is configured separately. Publishing source, deploying a backend revision, publishing website disclosures and distributing the app are separate release actions.

## Guest Coach AI

Coach drafting has an independent rollout switch and guest Firebase identity. Local plans do not depend on this service:

- Configure `COACH_FIREBASE_PROJECT_ID` and `COACH_FIREBASE_APP_ID` for a separate guest project and iOS registration. Enable Firebase Anonymous Authentication and App Attest for that app. Give the service account `firebaseauth.users.get` and `firebaseauth.users.delete` on the guest project only. The original Apple identity project retains its existing read-only verification permission. Supply a distinct, stable `COACH_DELETION_HMAC_KEY` of at least 32 bytes from Secret Manager whenever the guest identity is configured. Keep that key and the guest registration available with drafting disabled and through rollback so previously issued credentials can still complete deletion.
- Set `COACH_DRAFTS_ENABLED=true` to enable drafting and supply `COACH_RECEIPT_HMAC_KEY` from Secret Manager as a random secret of at least 32 bytes. Both generation paths share the service spending cap. Guests have a separate allowance of 5 drafts per UTC day and 30 per UTC month, with one active request and a two-per-minute burst limit.
- `POST /v1/coach/session` verifies anonymous guest authentication and App Check and returns a deletion-only credential. The app saves it in device-only Keychain before drafting.
- `POST /v1/coach/drafts` requires guest authentication, App Check, a request ID, the current Coach consent version, language and typed text. The provider receives only that text and language. It returns a draft intent for the app to validate and preview locally. Runner stores an HMAC and status in the 24-hour request receipt, without the prompt or draft. A retry with the same ID can return `IN_PROGRESS`, `COACH_COMPLETED` for a finished draft that cannot be replayed, or `COACH_REQUEST_ENDED` for a failed receipt. The request ID is reused when delivery is uncertain. The runner explicitly confirms a new draft.
- `DELETE /v1/coach/data` is available while drafting is disabled. It retires the verified guest in Firestore, clears prior receipt fingerprints, and deletes the Firebase guest identity. Retired guests cannot start a generation or receive an in-flight draft. A repeated deletion can complete after identity removal with fresh App Check and the Keychain deletion credential tied to the original guest and registration. A valid signed Firebase token for the original guest also works. Bounded quota records remain under the existing TTLs. Keep the guest identity configuration when disabling generation so cleanup stays available.

Validate a candidate with `coachReady:false` before enabling it. On a signed test device, check guest consent, bad or missing attestation, simultaneous use with an Apple identity, offline deletion and synthetic draft creation without any attached HealthKit data. Verify provider retention settings and release disclosures before routing traffic. The `store:false` request setting disables stored Responses state and does not promise zero provider retention. Keep the receipt key stable during the 24-hour retry window.

## Recorded Apple heart-rate zones

The current workout schema accepts optional `heartRateZoneSource` values `appleSystem`, `appleUser`, `appleApp` and `runnerCalculated`. Apple-sourced groups preserve all three to nine zones in order, the original durations, an absent first lower bound and an absent final upper bound. The first zone already includes the lowest range, so an Apple group has no separate below-zone-one bucket. Sensor sample coverage is independent of these recorded durations.

Clients without source metadata keep their previous Runner-calculated interpretation and request hashes. Publish the backward-compatible server schema and source-aware answer policy before distributing a client that sends Apple provenance or open endpoint bounds. The Pro checks above still apply to older message payloads.

## Consent, cleanup and acceptance

The current consent version is defined in both the iOS profile model and backend contracts. Rich workout attachments and optional self-reported gender require the updated consent; legacy consent accepts only its original profile/workout shape. Structured attachments omit raw Health samples, route coordinates and account identifiers. Free text may contain information the user enters. Provider requests use `store:false`; this is not a zero-retention guarantee.

Cleanup retires the installation credential or advances a legacy deletion epoch and removes cached generated text so in-flight requests cannot restore cleared output. Minimal quota guards remain. The client queues cleanup after consent withdrawal or local clearing when offline, and account deletion completes chat cleanup before deleting Firebase identity. Validate destructive flows with disposable accounts.

Before distribution, verify Chat without a Runner account, App Attest on a signed device, restore after relaunch, optional account logout/reconnect, transient network failures, stop/retry, consent withdrawal, offline cleanup recovery and disposable-account deletion. Check workout selection, saved context/drafts, zone summaries, missing measurements, units, German localization and accessibility with fixtures. Confirm current privacy disclosures and App Store answers against the actual distributed build. Keep personal inputs, generated replies, user identifiers and credentials out of validation logs.

## Rollback and rotation

Preserve a known-good image digest and revision before promotion. On failure, route traffic to that revision or deploy `CHAT_ENABLED=false`, then verify liveness and the expected readiness state. Disabling generation retains authenticated cleanup. Rotate provider credentials by adding a Secret Manager version, validating a candidate pinned to it, promoting the candidate, and then revoking the previous credential. Keep rotation dates and operator receipts in private release records.
