# Runner

A native iOS 26.0+ and watchOS 11.5+ running app. Latest Run shows recorded metrics, linked charts, splits, routes, and performance assessment. History provides filters, sorting, and local route density. Chat sits in the center of the tab bar and requires Runner Pro. Activity includes volume charts, a training calendar, recurring goals, and period comparisons. In Plans, runners can create free training schedules on the device. Live mirrors workouts recorded by Runner on Apple Watch.

Open **The Runner.xcodeproj** and select the shared **The Runner** scheme. The bundle ID and App Store SKU remain `com.run.mdo.analyze.track`; the Watch companion is `com.run.mdo.analyze.track.watchkitapp`. The existing icon is preserved.

## Build and test

Use Xcode 27 or newer with iOS and watchOS platform support installed. The iOS deployment target remains 26.0; Apple-recorded workout zone APIs are guarded for iOS 27 and newer. Validation uses installed Xcode 27 and iOS 26 simulators. The iOS scheme embeds the Watch app, so its asset compilation also needs the matching Watch platform/runtime.

```sh
scripts/test-ui.sh
scripts/test-matrix.sh
swift test --package-path Packages/RunCore
```

If command-line tools are selected globally, prefix commands with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`. Use a build/DerivedData path without a colon if a tool rejects the local checkout's display name.

`RunCore` contains deterministic calculations, wire contracts, route filtering, density, and comparable-history rules. Its tests also run in the RunnerTests target. Debug builds launched with `--runner-fixtures` use a temporary in-memory store of clearly named synthetic Watch workouts, never the user's Health store. This switch is excluded from Release builds.

## Free training plans

Choose **Plans → Create training plan** for a 5K (8 weeks), 10K (10 weeks), half marathon (12 weeks) or marathon (18 weeks). Enter your usual running volume from the past four weeks or confirm an estimate from Apple Health. Set your available days and long-run day, then preview the plan before starting it. Each distance has minimum training and availability requirements.

Plans work offline without a Runner account, Health authorization or Pro subscription. They use the local RunCore engine and do not consume Chat messages. Record workouts with your usual app or watch. Runner can match imported runs to scheduled sessions. Build 1016 enables local planning and keeps hosted AI drafting off. See [Plans release checks](docs/coach-release-validation.md).

## Runner AI chat

Chat requires Runner Pro for new messages. The onboarding offer is dismissible, and opening Chat without Pro presents the paywall. A runner can still read or delete their own saved conversations after expiry. No Runner login is required to subscribe, restore or chat. Apple may request App Store authentication during a purchase or explicit restore.

US plans are $5.99 per month or $44.99 per year, with seven days free for eligible annual subscribers. StoreKit supplies the localized terms and prices. Each App Store account has 40 messages per UTC day across devices, including during a trial, with no monthly message cap. The allowance resets at midnight UTC. Restoring Pro on another device does not transfer conversations.

First use requires an adult runner profile with native wheels: age 18–120, height 100–250 cm or feet/inches, and weight 30–300 kg or pounds. Gender is optional, self-reported in the profile editor, and never inferred from Apple Health. The profile and separate OpenAI sharing consent are stored locally for the current owner and editable in Settings. The richer profile/workout disclosure uses consent version `openai-chat-2026-11-26`; saved measurements survive the consent update. Unit switches preserve canonical cm/kg values. A server topic gate restricts chat to running, training, pacing, races, gear, running-specific fueling and recovery. General coaching works without recorded workouts.

The app stores conversations, drafts and profile locally. After consent, requests include typed messages, bounded relevant history, age/height/weight and optional self-reported gender, plus a numerical summary of the attached run when one is available. Structured inputs omit raw Health samples, route coordinates, device-owner source names and account identifiers. General running coaching remains available without a recorded run. Legacy demo chats remain labeled and read-only. Stop/retry, identity changes and deletion invalidate late replies. A message counts once its answer starts. Duplicate deliveries use the original receipt. The backend keeps separate limits on rapid requests and total service spending.

New chats attach the last imported run by default. When the workout library is empty, a new chat explains how to import runs through Apple Health and suggests general training questions. The notice disappears after the first message or when a workout arrives. Choose a past workout from the chat toolbar or summary card to start a new conversation with that run. Previous conversations keep their own workout context and saved drafts. Reported heart-rate zones stay visible in the summary without expanding the details, including time in each zone, BPM ranges and measurement coverage when available.

The attached running card retains distance, moving time and average pace, adds a measured pace graph, and expands to show available workout details: elapsed time, active/total energy, elevation gain, average/maximum heart rate, average power, cadence, recorded effort, and per-kilometer or per-mile splits. On iOS 27 and newer it imports the heart-rate zones saved with each HealthKit workout, including original bounds, durations and whether the configuration was automatic, set in Health, or supplied by the recording app. Recorded Apple groups take priority even when Runner zones are unset and retain all three to nine zones. A separately labeled calculation using Runner boundaries remains the fallback when a recorded group is unavailable. Current zone preferences never replace historical workout boundaries. Recorded post-workout readings from the first two minutes are not an invented recovery score. Missing measurements remain unavailable rather than becoming zero or estimated values.

The workout attachment is a bounded derived summary, not a complete Health record. Pace points, splits and post-workout readings use compact tuple arrays; long runs can omit intermediate points or splits, retaining the original split count. The iOS request builder shares a 7,000-byte ceiling across preflight, generation and live transport, pruning oldest history before further sampling the attachment. The backend bounds request plus policy overhead to 10,000 conservative input tokens. Older consent clients remain supported only with the legacy profile/workout shape; richer attachments and gender require the new consent. These November 26 changes are local implementation work and are not evidence of a production rollout.

The separate cloud project runner-chat-mdo91 is in europe-west1 and checks Firebase App Check and Apple subscription status for each Chat request. Firebase user credentials are still supported for deleting older account-owned replies. ServiceConfig.plist has independent account/history and chat URLs. See [chat deployment and validation](docs/runner-chat-deployment.md) for runtime state, credential rotation and acceptance evidence. Deterministic fixtures never use production services.

## Visual theme

Runner uses a dark interface with sporty yellow (`#D7FF00`) highlights, charcoal cards, and condensed metric values. Metric grids adapt to two columns on compact screens, four when their container is at least 720 points wide, and one at accessibility text sizes. Analytics sections use two columns from 840 points of available content width, including iPad split-view reflow. Yellow primary buttons have black labels; warnings and destructive actions retain their semantic colors.

Latest and historical runs share a compact summary with independent metric tiles. Activity groups calendar, goals, and period comparisons, and History places its run journal before the density map. The iOS icon and photo sticker use a yellow runner on black; Watch styling remains unchanged. Measurements, unit preferences, missing-data handling, routes, and photo-export typography remain the same.

The visual hierarchy references [Nike Run Club](https://www.nike.com/nrc-app) and [Strava’s Training Log](https://support.strava.com/en-us/articles/15402077-training-log). Contrast, scalable typography, and accessible controls follow [Apple’s accessibility guidance](https://developer.apple.com/documentation/accessibility/testing-system-accessibility-features-in-your-app).

See the [redesign screenshots and export examples](docs/redesign/README.md) and [validation notes](docs/validation.md).

## Run photos and videos

Tap the photo icon in **Latest Run → Run summary**, or open an older run from History, to create a run photo or video. Choose an image or video from the device’s Photos library, then drag or pinch the statistics block and optional GPS route independently. For videos, play/pause and the position slider let you inspect the clip beneath your overlays. **Crop** reframes the background; position buttons and the size slider provide alternatives to gestures. Original, Story (9:16), Portrait (4:5), and Square formats are available.

The overlay uses the selected run’s measured distance, average pace, and moving time with the current unit preference. **The Runner** appears in white and sporty yellow. GPS is drawn as solid route segments without map tiles or markers; pauses and missing/invalid GPS remain gaps. Select **Route** in **Edit layer** to choose White, Runner yellow (`#D7FF00`), Orange, Red, Green, Blue, Purple, Pink, or Black. Color choices survive reset, route toggling, and photo replacement. Indoor runs and runs without GPS still support statistics on either media type.

Select **Stats** in **Edit layer** to choose Leading, Center, or Trailing alignment and preview Sport, Clean, Rounded, Mono, or Serif fonts. The wordmark keeps its distinctive yellow R across metric fonts. **Include app icon** adds the yellow-on-black Runner icon as an independent sticker; select Icon to move or resize it. Changing photos or videos keeps your styling and overlays. Reset restores crop and layer positions/sizes while retaining styling and visible layers.

**Save Photo** or **Save Video** requests add-only Photos access. Saving closes the editor and shows **Image saved** or **Video saved**, with an action to share the exported media onward. **Share to apps** opens the native iOS chooser for compatible installed apps and services. Completed sharing closes the editor and shows **Image shared** or **Video shared**; cancelling or a sharing error keeps the edit available. App availability and final posting behavior depend on each destination’s share extension.

Editing stays on-device, requires no account, and does not attach media to history or upload it to Runner’s services. Photo exports are JPEGs with fresh pixels and no source-photo location metadata. Video exports are SDR MP4s with the stats, optional route, and icon applied throughout the clip; they preserve its duration, orientation, frame timing, and audio while omitting source metadata. **Cancel Export** stops video preparation and keeps your edit available. Temporary source copies and export files are removed after replacement, editor dismissal, or receipt/share dismissal. Original exports retain the media’s ratio up to a 2160-pixel long edge; social exports are 1080 pixels wide. Video dimensions are rounded down to even pixels for encoding. Editable compositions last only while the editor is open.

The route palette uses familiar UI colors plus the app’s yellow, including orange seen in [Strava route artwork](https://www.strava.com/sports/walking) and blue used in [Google’s route examples](https://developers.google.com/maps/documentation/routes/traffic_on_polylines). Preset names and checkmarks follow [Apple’s color guidance](https://developer.apple.com/design/human-interface-guidelines/color), so selection does not depend on color alone. Sharing uses [Apple’s activity controller](https://developer.apple.com/documentation/uikit/uiactivityviewcontroller) rather than app-specific posting integrations. The presets are curated for photo contrast and familiar route styling.

If Photos access is denied, **Share Instead** keeps the current composition available. Share a copy before changing access in Settings: iOS can restart Runner when permissions change, discarding an in-memory edit.

## Activity

The Activity tab defaults to **Current month** with the number of completed runs and daily bars. Switch between **Runs**, **Distance**, **Moving Time**, and **Elevation Gain**, or select **3 Months**, **6 Months**, or **Year** for monthly bars. Multi-month ranges include the current month plus the previous two or five months; Year starts at the beginning of the current calendar year. Custom dates use daily buckets through 31 days, weekly through 180 days, and monthly thereafter. Totals stop at the present time, empty buckets remain visible, and selecting a bucket reveals totals and matching runs. Distance and elevation honor unit preferences, with metric as the default. The monthly calendar provides intensity and day-to-run navigation.

Below the graph, goals show progress and active-day consistency. Two compact comparison groups retain Current month, Last month, Current week, and Last week totals for runs, measured distance, moving time, and distance-weighted average pace. Improvements compare the same elapsed calendar-day/time portion of the previous month/week. If the previous month is shorter, both comparison windows are capped at that month's length. Comparison dates are displayed explicitly; decreases and unchanged values are shown as well as increases. These comparisons describe changes in training volume and pace.

Periods use the device calendar and time zone, with runs assigned by workout start date. Missing distance is never fabricated: available totals are labeled as partial when necessary, and distance/pace comparisons are withheld when their inputs are incomplete. Imported history may itself be incomplete if Health access or synchronization is limited.

Open **Trends** from the Activity toolbar to see recent distance, comparable runs, recorded VO₂ max and heart-rate recovery, best efforts, and observed training load.

## Health import and Watch recording

HealthKit runs from any source are imported with source attribution, including Apple's Workout app. The newest run loads first; anchored queries backfill 40 changes per page, reconcile deletion, and persist checkpoints only after successful processing. Route anchors and recent-workout refresh handle delayed route/sample arrival. A Health authorization sheet completing is never treated as proof of read access.

SwiftData stores runs and analysis locally under `ApplicationSupport/RunnerHealth`, excluded from device backups and protected until first unlock after restart. Missing measurements remain unavailable rather than becoming zero. Raw HealthKit samples are not uploaded. Precise GPS routes stay on-device unless the user separately enables route sync.

Runner Watch owns HealthKit workout sessions and builders, records GPS when permitted, and can pause/resume/end/save independently of the phone. Session mirroring provides live measurements when connected. Apple Workout sessions are imported after completion; they are not mirrored live by Runner. Targets and optional haptics work locally offline. Without user-configured targets, Runner does not invent heart-rate zones.

## Cloud account and privacy

OpenAI running chat uses StoreKit, an adult runner profile and explicit sharing consent. Sign in with Apple is optional for separate cloud features. Measured statistics and photo editing work directly on the phone. Settings provides unit preferences, data clearing, sign-out, and account deletion after Apple reauthentication.

The iOS Firebase configuration supports authentication and App Check. The app contacts the account and history service and the separate OpenAI Chat API over HTTPS. Provider credentials are kept on the server.

## Private cloud history

In Settings, sign in with Apple and enable **Sync running history** to consent to durable storage of all imported runs, measured metrics, splits, chart aggregates, dated VO₂ max/recovery measurements, and saved AI reports in the Runner Firestore database. **Also sync precise GPS routes** is a separate opt-in. Disabling GPS sharing removes uploaded coordinates across the account. Offline withdrawals are persisted and retried when the phone reconnects. Disabling history pauses uploads and removes routes; numerical history remains until **Delete uploaded history** or **Delete cloud account**.

Each phone must opt in under the same Runner Apple identity. Runner uploads only Health records available on that phone; it cannot remotely query all Apple devices or recover Health records that have not synced to the phone. HealthKit read completion does not establish read access. Workout and measurement anchors propagate explicit deletions; empty reads do not imply deletion. Workout and deleted-route tombstones prevent older phones from restoring removed data. Per-user local checkpoints and server hashes deduplicate uploads; privacy revisions reject stale in-flight GPS uploads and invalidate checkpoints after cloud history is cleared.

Cloud checkpoint digests use `payloadDigest`, with `originalName: "hash"` for an in-place migration. The previous property name collided with Core Data's numeric `hash` accessor and could crash when saved checkpoints were fetched. Storage regressions cover reopening saved checkpoints and migrating an old populated store while preserving workouts, Health anchors, measurements, and deletion records. Updating does not require clearing local data.

## Release validation

Automated checks cover measurements, units, overlapping pauses, sparse heart-rate data, GPS gaps, delayed analysis input changes, density weighting, and comparable-history thresholds. Simulator UI checks use realistic fixtures and accessibility text sizes.

Before public distribution, validate on a signed physical iPhone/Watch pair:

- Apple sign-in, Chat consent, App Attest, live Chat, quota and offline fallback, and account deletion/revocation.
- Start/pause/resume/end/save outdoors with GPS and indoors without it; deny route/Health read access and verify unavailable states.
- Disconnect the iPhone during recording, continue local cues, reconnect, and confirm one Health workout and one imported run.
- Terminate/recover the Watch app during a workout and check retained metrics, pauses, and route gaps.
- Import Apple Workout runs, deliver a delayed route, sync repeatedly without duplicates, then delete a workout in Health and verify reconciliation.
- VoiceOver labels, large accessibility sizes, both units, empty states, and background Health refresh.

Xcode Cloud's **Runner main CI** workflow triggers on `main` with required archive and test actions for The Runner scheme, which includes the Watch companion. Both actions passed for the initial implementation on October 3, 2026. The original local RunCore and iOS 18.5 simulator suites each passed 11 tests; fixture UI checks covered normal and accessibility text sizes. Cloud archives and simulator tests do not establish physical Watch recording or connectivity behavior. The physical-device checklist above remains a release gate. This work does not submit the app for App Store review.

History sync validation: 16 RunCore tests and 17 iOS 18.5 simulator tests passed, including migration from the previous saved-workout schema using the actual storage models. The Swift history payload passed the backend contract; database persistence and GPS withdrawal also passed a disposable real-Firestore smoke test. Real Health uploads, native Apple authentication/App Attest, and Watch recording still require the physical-device checklist.

## iOS 26 UI and simulator automation

Runner now targets iOS 26.0+, follows system light/dark appearance, and uses native Liquid Glass navigation and actions. The Watch minimum remains watchOS 11.5. See [automated simulator UI tests](docs/ui-testing.md) for reproducible test commands and isolated fixtures, and [the visualization comparison](docs/visualization-roadmap.md) for the Strava-inspired analytics roadmap.

Local goals, best efforts, zones, training load, and repeated-route rules are documented in [training analytics](docs/training-analytics.md). Current test evidence is recorded in [implementation validation](docs/validation.md).
