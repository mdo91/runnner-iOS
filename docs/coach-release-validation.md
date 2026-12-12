# Runner AI Coach release validation

This checklist separates fixture behavior from the behavior observed on a signed iPhone. Record the results against the exact App Store or beta build. A checklist entry is not evidence that a device, provider, or release has passed.

## Configure the beta

- The tracked `Runner: Analyzer & Tracking/ServiceConfig.plist` keeps `COACH_ENABLED` false. Use `RUNNER_COACH_ENABLED=1` in the Debug app's launch environment for manual testing. Use the Coach UI fixtures for simulator runs. Set the flag in the designated beta build configuration and verify the value in the archived app.
- Supply the optional, bundle-local `CoachFirebase-Info.plist` for the guest Firebase registration if testing hosted AI. Keep the guest named Firebase app and App Attest configuration separate from the existing Apple account app. Supply the matching Firebase registration and receipt key through the candidate backend configuration. Keep operator configuration and secrets out of Git.
- Follow [the guest Coach AI deployment runbook](runner-chat-deployment.md#guest-coach-ai). Check `GET /health` on the candidate. `coachReady` tracks optional drafting independently of `chatReady`. Complete the backend and signed-device checks before distributing an AI-enabled beta. A local Coach beta exercises planning, imports, reviews, and adjustments without a guest service.
- Confirm the English and German consent text names OpenAI, describes the typed text and language sent on request, and explains deletion. See [the Chat deployment runbook](runner-chat-deployment.md#consent-cleanup-and-acceptance) for provider retention wording and evidence handling. Keep the legacy Apple sign-in, history, and GPS consent choices independent.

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
  -only-testing:RunnerUITests/CoachUITests
scripts/test-ui.sh
```

Use an installed simulator destination in place of the empty argument when needed. Run [the shared device matrix](ui-testing.md) for the release candidate. Test and compile from the same SHA, with a scratch DerivedData path if rerunning another worktree. Capture test counts, failures, and skipped cases from the result bundles. The backend cancellation test needs loopback networking, so rerun in an environment with that access if it could not bind.

Fixture coverage includes these behaviors:

- Create and reopen all four eligible plans. A signed-out runner can enter a baseline with Health permission denied and AI off. Invalid schedules or insufficient baselines explain what needs to change. Check a calendar date near midnight and a time-zone or daylight-saving transition.
- Verify the next session and weekly plan detail, matching against an existing imported workout, adjustment preview, explicit apply, undo, and a stale proposal. Preserve past outcomes and manual edits. Use English and German, large Dynamic Type, and VoiceOver to verify the plan and consent flows.
- Verify a missing import leaves the session pending. An ambiguous or off-day run requires a manual choice. Repeat and enrich the same import, then simulate a second source or a source deletion. Count a linked result once, with available measurements shown and missing values still unavailable.
- Verify the existing Chat and analytics regressions, including saved reports after workout enrichment and the original import order used by Chat.

## Verify on a signed iPhone

Use a signed install with the beta settings and the candidate backend. Record the hardware model, operating-system version, build number, app commit, and candidate revision.

### Local plan and Apple Health

1. With AI off and no Apple account connected, create a plan by entering a baseline. Select a workout, record it with the usual recorder, and open Runner after the workout is in Apple Health. Confirm its details import and the unambiguous matching path works. Repeat while offline once the workout is on the phone.
2. Mark a session missed or record an effort check-in, review the proposed change, apply it, relaunch, and undo it. Verify the race date, completed workouts, and unrelated sessions stay intact. Clear the plan through the local-data controls and verify that workouts in Apple Health remain available.
3. On each available recording setup, record a new outdoor run, treadmill run, and a structured interval run using the vendor's recorder. Enable Apple Health sharing in Garmin Connect or COROS before those tests. Open the vendor app when its sync requires foreground use. In Apple Health, verify a **running workout** appears before assessing Runner.

- **Apple Watch** — Compare the imported source, start, duration, distance, indoor status, and recorded route or samples with Apple Health. Check both an available measurement and a deliberately unavailable one.
- **Garmin Connect** — Check the documented vendor-to-Health path and the summary-only review. Check which optional fields Apple Health actually contains. Do not infer route or heart-rate series coverage from the existence of a workout record.
- **COROS** — Check indoor and outdoor workout categories through the current COROS app and Health permissions. Record precisely which summary and optional fields the test delivered. Inspect any interval data before claiming interval-level review.

For each device, also exercise delayed sync, a workout recorded outside the planned day, and reconciling two copies when the same activity is written to Apple Health by multiple apps. Leave any unavailable vendor/device case pending. Publish compatibility for the tested import path and measurement coverage only. These checks use the vendor's existing recorder and Apple Health import. Watch workout delivery and direct vendor integrations are outside this beta.

### Optional hosted drafting

1. On a fresh or reset signed app, open Coach without an Apple account. Before accepting consent, verify that no guest account or provider request is created. Consent using a disposable session, submit a synthetic request, and verify App Attest and guest auth work without a sign-in prompt.
2. Ask for each supported race distance, then ask to move or shorten a session. Check that AI produces a preview and leaving the preview preserves the current plan. Confirm one valid draft and reject or refresh an edit after the plan revision changes. Exercise an unknown or unavailable field and a temporary network failure.
3. With a separate disposable Apple session also active, opt out or select **Delete AI Data** during a guest request. Verify the late response is ignored, the local plan remains, and the Apple session is untouched. Retry offline cleanup on reconnect using the original guest session and record the result.
4. Disable only Coach drafting on a candidate revision and verify `coachReady:false`, local Coach workflows still available, generation unavailable, and authenticated guest deletion still succeeds. Verify legacy Chat readiness and existing behavior independently. No provider request should run when drafting is disabled.

## Capture release evidence

For each case, record the scenario, exact build and relevant fixture or device, configuration, expected behavior, observed behavior, and status. Use **passed**, **failed**, or **pending** with an explanation for a skipped case. Keep result bundles and screenshots privately without including prompts, personal measurements, route coordinates, account identifiers, tokens, or device serials.

Before approving release, require all four local plans to work offline, each workout to count at most once in the plan, user confirmation for AI edits, and a tested recovery path for delayed imports, stale drafts, and disabled drafting. Document any blocked real-device or candidate checks separately.

Collect beta outcomes through voluntary tester feedback using aggregate counts. This checklist adds no telemetry:

- **First workout completion** — Count plan starters who report completing their first scheduled session within seven days of that session's scheduled date, divided by starters with at least seven days of observation.
- **Manual match corrections** — Count reviewed HealthKit matches that needed an unlink or reassignment, divided by reviewed HealthKit matches.
- **Week-four guided workout completion** — Count plan starters who report completing at least one scheduled session during days 22 through 28 after the first scheduled session, divided by starters observed through day 28. Report the cohort size and separate pauses and missing follow-up from observed non-completion.
