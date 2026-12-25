# Runner training plans release validation

This checklist separates fixture behavior from the behavior observed on a physical device running a signed build. Record the results against the exact App Store or beta build. A checklist entry is not evidence that a device, provider, or release has passed.

## Verify the 1.0.1 release configuration

- In build 1016, verify that the archived app’s `ServiceConfig.plist` contains `COACH_ENABLED=true` and `COACH_AI_ENABLED=false`. Check the archive as well as the tracked configuration. Debug fixtures can override feature availability.
- On a normal signed launch, close the onboarding offer and verify that the tabs appear in order from left to right as Latest, History, Chat, Activity and Plans. In German, check for Aktuell, Verlauf, Chat, Aktivität and Pläne. While signed out and without Pro, open Plans and tap Create training plan. Check that 5K (8 weeks), 10K (10 weeks), half marathon (12 weeks) and marathon (18 weeks) are available. No hosted drafting entry should appear.
- From Plans, open the center Chat tab without Pro and verify that dismissing the offer returns to Plans. With Pro, verify that Chat opens directly and that the local plan stays available after the subscription expires. Creating or following a plan must never consume Chat messages.

## Separate hosted AI beta

- For a hosted AI beta, set `COACH_AI_ENABLED=true` and an explicit HTTPS `COACH_API_BASE_URL` for the zero-production-traffic candidate. Keep the original Chat URL. Bundle `CoachFirebase-Info.plist` from the guest registration and check the production App Attest entitlement in the signed archive. Keep the guest named Firebase app and App Attest configuration separate from the existing Apple account app. Configure the matching guest Firebase registration and the receipt and deletion keys on the candidate backend. Keep operator configuration and secrets out of Git.
- Follow [the guest Coach AI deployment runbook](runner-chat-deployment.md#guest-coach-ai). Check `GET /health` on the candidate. `coachReady` tracks drafting configuration independently of `chatReady`. A signed synthetic draft verifies the guest IAM permissions, App Attest, and the provider response. Complete the backend and signed-device checks before distributing an AI-enabled beta. Use disposable beta guests and complete their deletion on the original candidate before switching the app to a different Coach URL or guest Firebase registration. Local planning, imports, reviews and adjustments work without a guest service.
- Before enabling the hosted feature, verify the English and German in-app consent, [website privacy text](release/website-copy.json), and App Store privacy answers against the signed build. Check typed text and language, the separate Firebase guest identifier, receipt retention, and deletion. Runner Pro Chat uses StoreKit and App Check without a Runner login. Keep Sign in with Apple optional for cloud history. See [the Chat deployment runbook](runner-chat-deployment.md#consent-cleanup-and-acceptance) for provider retention wording and evidence handling. Keep the legacy Apple sign-in, history, and GPS consent choices independent.

## Run automated checks

Use Xcode 27 and Node 22 or newer. Run from the checkout root:

```sh
xcrun swift test --package-path Packages/RunCore
python3 scripts/compile-localizations.py --check
(
  cd backend/chat
  npm ci
  npm test
  npm run build
)
scripts/test-ui.sh '' \
  -only-testing:RunnerTests/CoachPlanStoreTests \
  -only-testing:RunnerUITests/CoachUITests \
  -only-testing:RunnerUITests/ProPaywallUITests
scripts/test-ui.sh
```

Use an installed simulator destination in place of the empty argument when needed. Run [the shared device matrix](ui-testing.md) for the release candidate. Test and compile from the same SHA, with a scratch DerivedData path if rerunning another worktree. Capture test counts, failures, and skipped cases from the result bundles. The backend cancellation test needs loopback networking, so rerun in an environment with that access if it could not bind.

Check the following behaviors with fixtures and signed-device tests as applicable.

- Create and reopen all four eligible plans. A signed-out runner can enter a baseline with Health permission denied and AI off. Invalid schedules or insufficient baselines explain what needs to change. Check a calendar date near midnight and a time-zone or daylight-saving transition.
- Verify today’s completed workout and the next uncompleted workout both appear. Check schedule refresh after returning to the foreground and at midnight in the plan’s time zone. Exercise adjustment preview, apply, prescribed rest after relaunch, undo, and a stale proposal. Preserve past outcomes and manual edits. Use English and German, large Dynamic Type, and VoiceOver to verify the plan and consent flows.
- Verify a missing import leaves the session pending. An ambiguous, off-day, or pre-activation run requires a manual choice. Repeat and enrich the same import. Simulate a duplicate source, a distinct late candidate, a partial import, and a source deletion. Verify the manual choice and check-in survive partial imports. Count a linked result once, with available measurements shown and missing values still unavailable.
- Verify the existing Chat and analytics regressions, including saved reports after workout enrichment and the original import order used by Chat.

## Verify on a signed device

Use the release configuration for local plan checks. Use a separate beta build and the candidate backend for hosted drafting checks. Record the hardware model, operating-system version, build number, app commit, and candidate revision.

### Local plan and Apple Health

1. With AI off and no Apple account connected, create a plan by entering a baseline. Select a workout, record it with the usual recorder, and open Runner after the workout is in Apple Health. Confirm its details import and the unambiguous matching path works. Repeat while offline once the workout is on the phone.
2. Mark a session missed or record an effort check-in, review the proposed change, apply it, relaunch, and undo it. Verify the race date, completed workouts, and unrelated sessions stay intact. Clear the plan through the local-data controls and verify that workouts in Apple Health remain available.
3. On each available recording setup, record a new outdoor run, treadmill run, and a structured interval run using the vendor's recorder. Enable Apple Health sharing in Garmin Connect or COROS before those tests. Open the vendor app when its sync requires foreground use. In Apple Health, verify a **running workout** appears before assessing Runner.

- **Apple Watch** — Compare the imported source, start, duration, distance, indoor status, and recorded route or samples with Apple Health. Check both an available measurement and a deliberately unavailable one.
- **Garmin Connect** — Check the summary-only review. Garmin documents workout sharing after successful Garmin Connect sync, with GPS routes excluded and heart rate for timed workouts limited to high and low values. Record which optional fields this configuration delivered. [Garmin Connect and Apple Health](https://support.garmin.com/en-US/?faq=lK5FPB9iPF5PXFkIpFlFPA)
- **COROS** — Enable Health sharing in the COROS app and verify both indoor and outdoor running workout records. Record the summary and optional fields present, including any interval data. [COROS setup](https://support.coros.com/hc/en-us/articles/360041549551-Connecting-Apple-Health-with-COROS-App), [COROS iOS release notes](https://support.coros.com/hc/en-us/articles/5146420791060-COROS-App-Release-Notes-iOS)

Record the vendor app version and inspect the workout source in [Apple Health Data Sources & Access](https://support.apple.com/en-us/108779). For each device, also exercise delayed sync, a workout recorded outside the planned day, and reconciling two copies when the same activity is written to Apple Health by multiple apps. Leave any unavailable vendor/device case pending. Publish compatibility for the tested import path and measurement coverage only. These checks use the vendor's existing recorder and Apple Health import. Watch workout delivery and direct vendor integrations are outside this beta.

### Optional hosted drafting

1. On a fresh or reset signed app, open Plans without an Apple account. Before accepting consent, verify that no guest account or provider request is created. Consent using a disposable session, submit a synthetic request, and verify App Attest and guest auth work without a sign-in prompt.
2. Ask for each supported race distance, then ask to move or shorten a session. Check that AI produces a preview and leaving the preview preserves the current plan. Confirm one valid draft and reject or refresh an edit after the plan revision changes. Exercise an unknown field and simulate a lost response. Retry the same request. Verify that a completed draft cannot be replayed and that a new billable request needs confirmation. Spread the six create/edit cases across disposable guest identities or UTC days to stay within the five-draft daily limit.
3. With a separate disposable Apple session also active, opt out or select **Delete AI Data** during a guest request. Verify the late response is ignored, the local plan remains, and the Apple session is untouched. Retry offline cleanup on reconnect. Test loss of the original Firebase session and loss of the first deletion response separately. Check that the saved deletion credential can finish cleanup in both cases and that new drafting is blocked until the server acknowledges deletion.
4. Disable only Coach drafting on a candidate revision and verify `coachReady:false`, local training plans still available, generation unavailable, and authenticated guest deletion still succeeds. Verify Pro Chat readiness and access controls independently. No provider request should run when drafting is disabled.

## Capture release evidence

For each case, record the scenario, exact build and relevant fixture or device, configuration, expected behavior, observed behavior, and status. Use **passed**, **failed**, or **pending** with an explanation for a skipped case. Keep result bundles and screenshots privately without including prompts, personal measurements, route coordinates, account identifiers, tokens, or device serials.

For the local release, verify that all four plans work offline, each workout counts at most once in the plan, and delayed imports can be reconciled. For a hosted beta, also verify confirmation before AI edits and recovery from stale drafts and disabled drafting. Mark checks pending until verified on the intended build. Record the app SHA, image digest, backend revision, and tested device and app versions.

Collect beta outcomes through voluntary tester feedback using aggregate counts. This checklist adds no telemetry:

- **First workout completion** — Count plan starters who report completing their first scheduled session within seven days of that session's scheduled date, divided by starters with at least seven days of observation.
- **Manual match corrections** — Count reviewed HealthKit matches that needed an unlink or reassignment, divided by reviewed HealthKit matches.
- **Week-four guided workout completion** — Count plan starters who report completing at least one scheduled session during days 22 through 28 after the first scheduled session, divided by starters observed through day 28. Report the cohort size and separate pauses and missing follow-up from observed non-completion.
