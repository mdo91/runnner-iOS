# Automated simulator UI tests

Runner requires iOS 26.0. The automated UI test script accepts simulator destinations only.

## Run

Use Xcode 27 or newer and an installed iOS 26 or 27 simulator runtime. Native recorded-zone conversion tests require iOS 27; iOS 26 continues to support the labeled calculated fallback.

```sh
scripts/test-ui.sh
```

With no destination argument, the runner creates and removes a disposable iPhone 16 / iOS 26.0 simulator. UUID destinations wait for simulator boot and data migration to finish before XCTest launches. An explicit destination reuses your chosen simulator. Builds use ARM64 with two workers to limit memory usage.

The shared `Runner.xctestplan` includes `RunnerTests`, `RunnerStoreKitTests` and `RunnerUITests`. This command runs a single UI scenario.

```sh
scripts/test-ui.sh 'platform=iOS Simulator,name=iPhone 16,OS=26.0' -only-testing:RunnerUITests/RunnerUITests/testNavigationAndActivityCheckpointRegression
```

Set `RUNNER_DERIVED_DATA` to reuse a dependency checkout and `RUNNER_RESULTS_DIR` to choose an artifact directory. Defaults are `/tmp/runner-activity-derived` and `/tmp/runner-ui-results`. Every invocation creates a new `.xcresult`; failures are not automatically retried. Open the bundle in Xcode to inspect screenshots, failures, and test timings.

Set `RUNNER_BUILD_JOBS=1` to limit compilation to one worker when memory is constrained. Simulator destinations remain serial, and disposable simulators are shut down and deleted after each run.

After a successful `xcodebuild`, the runner verifies recorded test counts and failures through the compatible result-object reader and saves a sibling `-summary.json`. Empty/all-skipped results fail validation. This also avoids Xcode 27's newer summary reader returning `unknown` with zero tests for some iOS 26.5 bundles; the recorded action metrics still contain the executed counts and failures.

UI tests also save a direct screenshot and accessibility tree at teardown in the sibling `-screenshots` directory. The runner forwards this location with `TEST_RUNNER_RUNNER_EVIDENCE_DIR`; direct Xcode runs use `/tmp/runner-ui-results/direct-screenshots`. These copies survive disposable-simulator cleanup when a toolchain cannot decode older-runtime attachments. Failed accessibility audits record the detailed issue description. The original `.xcresult` and console log remain the authoritative test outcome; screenshot copies do not change failures or enable retries.

## Plans and Runner Pro

Launch the signed build normally. Verify that Latest, History, Chat, Activity and Plans appear from left to right. Chat should be centered. In German, the rightmost tab should read Pläne. Follow the [Plans release checks](coach-release-validation.md) to exercise manual plan creation, local persistence and workout matching with hosted drafting off.

`RunnerStoreKitTests` uses the local StoreKit catalog in `RunnerStoreKitTests/RunnerPro.storekit`. Keep the product identifiers, subscription group, periods and annual trial in sync with [release metadata](release/app-store-metadata.json). The hosted test manages a disposable StoreKit session. It never sends Xcode transactions to a live server.

`ProPaywallUITests` uses Debug fixtures to check onboarding dismissal, free access to Plans, the separate Pro Chat paywall, the trial and paid buttons, the German offer and accessibility text sizes. The [annual](release/subscription-review/Runner-Pro-Annual.png) and [monthly](release/subscription-review/Runner-Pro-Monthly.png) review images are the unedited US paywall captures from the simulator.

A physical-device check can verify App Check and Apple entitlement verification without generating a reply. For a development-signed build only, add `RUNNER_SANDBOX_CHECK` to the Swift active compilation conditions and set the scheme launch environment variable `RUNNER_SANDBOX_CHECK=1`. Do not select a local StoreKit configuration. The check sends an empty JSON object to the sandbox. With valid App Check and no purchase proof, expect `PRO_REQUIRED`. After an active sandbox purchase, expect `CONSENT_REQUIRED`. That response confirms the request reached consent validation after the server verified the signed subscription. No message, profile, consent flag or workout is sent. The check logs only catalog flags and result codes. Ordinary builds omit the check.

`LiveChatAcceptanceUITests` is separate. It requires a signed device, a verified subscription, an adult profile and explicit consent. Only enable `RUNNER_LIVE_CHAT_ACCEPTANCE` for an authorized live run. That test sends questions and consumes the test account’s allowance. See the [sandbox checks](runner-chat-deployment.md#candidate-deployment).

## Recorded Apple workout zones

The `apple-zones` fixture supplies recorded system, Health-user and workout-specific groups with original bounds and durations; it leaves Runner settings unset. Recorded-zone UI tests verify that these groups appear without manual configuration, still take priority after changing Runner settings, follow workout selection and saved conversations, and retain all nine custom zones at German accessibility text sizes. Existing scenarios separately cover Runner-calculated zones and unavailable data.

On iOS 27 or newer, the native adapter reads `HKWorkout.zoneGroupsByType` for heart rate. Native unit tests create HealthKit zone configurations to verify zero-based index conversion, optional endpoint bounds and source mapping without writing Health records. Core tests cover old payload decoding, validation and preservation after empty reads. Chat tests cover legacy attachment enrichment, same-run selection refresh and immutable retry requests. Backend tests cover source-aware validation and provider payloads.

Existing stored workouts receive a resumable versioned refresh; an OS without the API does not mark the iOS 27 migration complete. Zone-only enrichment preserves import ordering. An opt-in Debug launch with `RUNNER_ZONE_DIAGNOSTICS=1` emits only aggregate supported/backfill/count flags after sync, with no dates, workout identifiers, zone boundaries or raw samples.

Apple references: [accessing workout zone data](https://developer.apple.com/documentation/healthkit/accessing-workout-zone-data), [workout zone groups](https://developer.apple.com/documentation/healthkit/hkworkout/zonegroupsbytype). Recorded groups are optional; older workouts may not expose them.

November 28 validation passed 65 RunCore tests, 31 backend tests and 130 selected iOS unit tests, including all three native HealthKit conversion cases on iOS 27. The final focused UI run passed all eleven scenarios with zero failures, skips, result errors or warnings. The scroll helper uses fast traversal for distant controls and measured alignment in leading padding near the target, avoiding both scrollbar interception and large-text overshoot. Failed intermediate bundles are retained separately from this successful run.

## Simulator launch recovery

Use a dedicated simulator for Runner when other apps are under UI automation. Sharing a device can move keyboard focus to another app and invalidate a typing test. Keep build and result directories on a volume with room for the artifacts; first boot and runtime cache preparation also need free space on the system volume.

When the simulator launch bridge stalls and CoreSimulator reports a missing dyld shared cache, prepare only the runtime used by the test device. For an installed iOS 26.5 runtime:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun simctl runtime dyld_shared_cache update com.apple.CoreSimulator.SimRuntime.iOS-26-5
xcrun simctl bootstatus SIMULATOR_UUID -b
xcrun simctl io SIMULATOR_UUID screenshot /tmp/runner-simulator-ready.png
```

Match the runtime identifier to the chosen device. Wait for cache generation and boot migration to complete, then confirm the display bridge responds before starting the test run. A runtime-specific cache update and a dedicated device allow recovery without restarting shared simulator services. Keep failed result bundles when retrying so infrastructure failures remain distinguishable from assertions.

## Workout picker and zone scenarios

The focused chat checks cover selecting an older run and restoring the original conversation/draft, resetting to the last import, picker cancellation and empty history, German accessibility text size, visible heart-rate zones, expanded details, imperial units and missing measurements.

`testHeartRateZonesAreVisibleWithoutExpandingSummary` explicitly configures maximum heart rate and generates boundaries through Settings before checking the chat card. Ordinary fixtures leave zones unset, just as a new installation does. `testPartialWorkoutUsesChartFallbackAndKeepsAvailableEnergy` checks the unavailable-zone state and verifies that no zone row is invented.

Validation on November 28, 2026 passed all eight focused checks on iPhone 17 Pro / iOS 26.5 after runtime cache preparation. The result bundle recorded eight tests, zero failures, zero skips and zero errors or warnings. Repeat that selection with:

```sh
scripts/test-ui.sh 'platform=iOS Simulator,id=<SIMULATOR_UUID>' \
  -only-testing:RunnerUITests/ChatUITests/testGermanLargeTextWorkoutCardCanExpandAndReadRecordedDetails \
  -only-testing:RunnerUITests/ChatUITests/testHeartRateZonesAreVisibleWithoutExpandingSummary \
  -only-testing:RunnerUITests/ChatUITests/testHistoricalWorkoutStartsNewChatAndRestoresItsOwnSummary \
  -only-testing:RunnerUITests/ChatUITests/testPartialWorkoutUsesChartFallbackAndKeepsAvailableEnergy \
  -only-testing:RunnerUITests/ChatUITests/testWorkoutCardShowsRecordedPaceGraphAndExpandableSummary \
  -only-testing:RunnerUITests/ChatUITests/testWorkoutCardUsesImperialDistanceAndPaceWithCanonicalHeartRateAndEnergy \
  -only-testing:RunnerUITests/ChatUITests/testWorkoutPickerCancellationKeepsDraftAndEmptyHistoryIsExplained \
  -only-testing:RunnerUITests/ChatUITests/testWorkoutPickerSupportsGermanLargeText
```

## Isolation

### Run photo and video editor

`RunPhotoTests` covers moving-time/unit formatting, segmented GPS projection and longitude wrapping, overlay bounds, crop coverage, image decoding/orientation, export dimensions and colors, metadata, and temporary share-file cleanup. JPEG attachments retain rendered artwork for visual inspection.

The six `testRunPhoto…` UI scenarios cover Latest and History entry points, independent gestures, accessible position/size controls, cropping, export, missing routes, loading retry, save denial, and large-text landscape layouts. Alignment/font previews, independently movable icon stickers, visibility restoration, reset, and photo replacement are included. Debug fixture mode supplies a deterministic image and renders real JPEGs while substituting Photos writes and share presentation; it never changes the user's photo library. `photo-load-failure` fails the first image attempt, and `photo-save-denied` simulates denied add-only access while still allowing the share fallback. Existing `indoor` and `partial` fixtures cover unavailable data. Release builds ignore all fixture controls.

Rendering tests exercise every font/alignment combination with metric, imperial/hour-long, and missing values. They check measured bounds and label alignment, a fixed vector wordmark, icon asset availability and clamping, overlap selection priority, and exports with the icon in all four formats.

The editor’s contrast audit covers visible controls, including revealed font previews. It excludes text inside the scalable photo artwork, whose background and scale are user-controlled, and offscreen ScrollView descendants beneath the fixed footer that iOS 26's audit still reports. The interaction scenario exercises all five font choices and their selected accessibility state. The complete metrics are also exposed as one VoiceOver label. Export tests inspect the actual artwork’s colors, dimensions, and orientation independently.

The full-screen editor explicitly inherits the presenting screen's dynamic text size. The large-text scenario asserts a single column of font previews at accessibility sizes before rotating and auditing the visible controls.

`RunVideoTests` exports actual generated moving clips in all four formats and checks duration, audio presence/timing, motion between frames, overlay pixels against the transparent preview artwork, and rotated/cropped frames against the image renderer. A neutral-gray clip checks background RGB drift within three levels and opaque colored artwork within six levels. A delayed-first-frame clip checks poster loading, black-plus-overlay leading frames, and unchanged audio timing/duration. Silent clips, even output dimensions, unreadable media, cancellation, and temporary-file ownership are covered. Save tests verify cancellation before/during authorization prevents a Photos transaction, while an accepted transaction still reports success.

The five `testRunVideo…` UI scenarios exercise playback/scrubbing, crop/save/share receipts, load retry, denied saving, sharing cancellation/failure/retry, replacing video with a photo while retaining styling, cancellation during Photos authorization, and hiding Cancel Export while Photos commits. Debug fixtures generate real clips and use real MP4 exports while substituting Photos writes and share destinations; the authorization/commit scenarios delay those phases to make the controls observable.

For native-device acceptance, select local and iCloud photos and videos, cancel and retry selection, verify add-only permission denial and success, and open/dismiss the native share sheet on iPhone and iPad. Confirm the saved JPEG or MP4 matches the preview; for video, check portrait/landscape orientation, audio, scrubbing, and the overlay throughout a longer clip. Native permissions and iCloud download behavior are separate from deterministic fixture coverage.

For manual native Photos checks in a disposable simulator, launch a Debug fixture scenario with `RUNNER_NATIVE_PHOTOS=1`. This uses the real picker, Photos writer, and share sheet while retaining isolated workout data and disabled cloud/Health services. Seed only that simulator’s library with `simctl addmedia`; the normal fixture suite never enables this override.

Debug builds accept `--ui-scenario SCENARIO`. Each test supplies a unique `RUNNER_TEST_ID` for an isolated preferences suite; workout data uses an in-memory SwiftData container. Relaunching with the same ID retains local settings within that test. Fixtures use a fixed October 9, 2026 clock, Gregorian calendar, Istanbul timezone, and Monday-start weeks.

Fixture launches wait for the Settings control's `Fixtures ready` accessibility value before interacting. This value is exposed only in fixture mode and follows analytics loading, so tests do not mistake a pending snapshot for measured zero totals. Zone assertions reveal the corresponding row before reading it, including after scrolling to trailing-load totals.

Scenarios include `populated`, `empty`, `partial`, `paused`, `indoor`, and `repeated-route`. Populated fixtures contain nine runs spanning the current month and earlier months, with routes, splits, heart rate, power, form data, and dated endurance measurements.

Fixture mode bypasses Firebase setup, Health authorization/imports, cloud sync, AI analysis, and Watch activation. Release builds ignore all fixture controls. Maps may retrieve standard MapKit tiles; tests assert recorded route data rather than tile imagery.

`testFixtureCloudDeleteKeepsLocalRunsWithoutReportGeneration` confirms the fixture cloud-history action preserves local runs and checks that the app exposes no legacy report-generation controls.

`RUNNER_APPEARANCE=light|dark` records the requested fixture appearance; the production dark theme takes precedence. `RUNNER_LARGE_TEXT=1` selects accessibility-sized text. Functional assertions use accessibility identifiers and measured values rather than screenshots. Screenshots remain visual-review evidence.

## Matrix

Run the full suite on iPhone 16 / iOS 26.0. Run navigation and appearance smoke tests on a recent iOS 26 runtime, iPhone SE, and iPad Air. Use portrait and landscape plus accessibility text sizes. Restore simulator accessibility preferences after Reduce Motion/Transparency checks. Numerical DST, interpolation, coverage, and route-matching edge cases belong in RunCore tests.

The contrast audit excludes content occluded behind the bottom glass tab bar. Fully visible app content remains subject to contrast checks. Simulator Settings automation enables Reduce Motion, Reduce Transparency, and Increase Contrast and restores their initial values after its check.

## Interactive analytics scenarios

`testVolumeRangesMetricsAndBucketDrilldown` checks month/3-month/6-month/year fixture counts (3/7/8/9), all four metrics, custom dates, accessible chart data, and matching runs. `testCalendarAndHistoryFilters` checks day/month navigation, indoor/outdoor filters, pace sorting, and detail navigation. `testLinkedSamplesSplitsAndMissingSensors` checks sample selection, split selection, paused recordings, and missing power.

RunCore/iOS unit tests cover daily buckets across DST, validated distance interpolation, pause boundaries, rejected overlapping samples, unit conversion, missing altitude, source filtering, series caps and gaps, and cache invalidation. Numeric tests do not depend on chart rendering.

Custom-date regressions reopen and reapply past ranges across DST and verify through-now/midnight endpoints without expanding the selected dates. `AnalyticsStoreTests` delays and completes injected refreshes out of order to verify that stale results cannot replace the current revision.

## Training performance scenarios

`testGoalsCreateEditPersistAndDelete` creates and edits a distance goal, relaunches with isolated preferences, and deletes it. `testHeartRateZoneSettings` verifies that invalid settings cannot be saved, generates zone boundaries from the entered maximum heart rate, and returns to Latest after saving. `testRepeatedRouteNavigation` opens the runs for a repeated route and checks its completion count. `testAppOwnedScreenAccessibility` audits the empty Latest, History, and Chat screens and the Settings screen. A separate audit covers Activity.

The numerical suite also checks exact zone boundaries, below-zone and above-maximum time, paused pulse coverage, the inclusive 80% threshold, elapsed efforts with internal pauses, interpolation, exclusions, annual filtering, preference serialization, and route false matches.

Best-effort candidates include pause boundaries inside distance samples, so a fastest window ending before or beginning after an internal pause is considered without dropping pauses from elapsed time.

To review a specific screenshot in a bundle, use Xcode or `xcrun xcresulttool export attachments --path RESULT.xcresult --output-path OUTPUT --test-id 'RunnerUITests/TEST_NAME()'`. Keep the initial failure bundle when rerunning a repaired test.

`mixed-source` adds a second Health workout source for filter assertions. `testRecordedChartsAndDistanceAxes` switches every recorded chart, time/distance axes, and sample selection; `testHistorySourceAndDistanceFilters` covers source, measured-distance thresholds, resetting, and custom-date application. All screen-edge scrolling accounts for an onscreen keyboard and stays outside route maps on iPad. Goal tests submit numeric input and wait for keyboard dismissal before saving, avoiding stale modal coordinates in the iOS 26 iPad runtime. Screenshots capture the full screen, including landscape, and are retained on both success and failure.

## Serial matrix runner

The matrix includes the focused Xcode Cloud regression scenarios on iPhone SE and iPhone 16 Pro Max / the recent runtime (26.5 by default). To reproduce only either cloud layout:

```sh
RUNNER_SKIP_FULL_SUITE=1 RUNNER_MATRIX_FILTER=Runner-Cloud-SE-UI scripts/test-matrix.sh
RUNNER_SKIP_FULL_SUITE=1 RUNNER_MATRIX_FILTER=Runner-Cloud-Max-UI scripts/test-matrix.sh
```

Fixture launches set `TZ=America/Los_Angeles` independently of the Istanbul analytics calendar. Calendar month/day labels explicitly use the analytics calendar's timezone; this exercises the previous-month/day regression seen on cloud hosts. Tests reveal lazy/offscreen Form controls before checking them, keep targets above the bottom tab bar, scroll explicitly toward earlier fields, wait for sheet/keyboard dismissal, and wait for asynchronous labels with a bounded expectation. Accessibility checks wait for SpringBoard notification banners to disappear, so a simulator's Apple Intelligence notification cannot obscure the app. Contrast and clipping remain audited without a new exclusion.

Settings uses adaptive readable footer colors, heading rows within opaque cards, persistent wrapping target labels, inline unit choices, and a compact title. Run rows include their empty spacing in their tap area, so their center opens details on wide screens.

`scripts/test-matrix.sh` runs the full iPhone 16 / iOS 26.0 suite and then appearance, accessibility, navigation, goals, and repeated-route smoke on disposable SE / 26.0, iPad Air / 26.0, and iPhone 17 Pro / 26.5 destinations. Each simulator is deleted before the next starts, including on failure. Set `RUNNER_RECENT_RUNTIME=iOS-26-4` (or another installed iOS 26 runtime) to change the recent runtime. Set `RUNNER_SKIP_FULL_SUITE=1` to run only the matrix after an already completed functional run. Use `RUNNER_MATRIX_FILTER=Runner-SE-UI`, `Runner-iPad-UI`, or `Runner-Recent-UI` to check a single matrix destination after a specific repair. Results use the same unique bundle directory as `test-ui.sh`.

## Yellow dashboard theme

The two `testYellowDashboard…` scenarios check production dark appearance even when a fixture requests light, yellow rendered pixels, metric-grid column placement, large-text reflow, minimum photo-action hit size, History navigation, the native dark tab bar on every tab and after pushing Run Details, and accessibility auditing. On iPad, the appearance scenario rotates to landscape and checks that the summary and route use separate columns. Screenshots of Latest, History, Activity, and Chat are retained alongside the test result. Native-bar pixel checks convert point coordinates using the screenshot/window dimension ratios, since XCTest can return Retina pixels with image scale 1. Scroll gestures use the visible scroll-view bounds rather than a fixed fraction of the screen, including with opaque native bars and the keyboard. The icon rendering test checks opaque 1024-pixel artwork with a yellow runner and black background. Existing scenario coverage continues to exercise filters, chart selections, goals, Settings, units, reduced motion/transparency, and the photo editor.
