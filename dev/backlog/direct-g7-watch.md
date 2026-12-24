# Direct G7 on the watch: scope

Scope only, no implementation. Ground truth for the code references:
BioKernel branch `direct-g7-watch` at ba67b2b, with `ios/G7SensorKit`
pinned to f455451 (loopandlearn `feat/trio-g7-direct`) and `ios/LoopKit`
to ff8c30e2. Trio is `/Users/kingst/work/Trio`, local `dev` at dcd3fee04
(2026-12-05), which pins G7SensorKit b44b00b (`trio-next-dev`) and
LoopKit 15324ca4.

## 1. What changes, in one sentence

The watch app builds its own `G7CGMManager` from a small configuration
the phone exports (sensor name, activation time, pairing code), pairs
with the sensor in the sensor's separate watch display slot, and reads
it every 5 minutes on its own, so the watch shows glucose when the phone
is not there. The phone's closed loop does not change and never
consumes a watch reading.

## 2. The main finding: this already exists upstream

We do not have to design the Bluetooth side. Two pieces landed in the
last eight weeks:

- **G7SensorKit `trio-next-dev`** (b44b00b, 85 commits past our pin) has
  a `G7SensorKit-watchOS` framework target, a watch-only connection
  strategy (`G7SensorKit/G7CGMManager/G7WatchAcquisition.swift`), a
  "Read on Apple Watch" switch in the G7 settings screen, and a
  phone-to-watch hand-off (`exportConfiguration()` on the phone,
  `init?(adopting:localState:)` and `adoptConfiguration(_:)` on the
  watch).
- **Trio PR #1809** (871c9dc2e, merged 2026-11-27, "Add Dexcom G7 Direct
  to Watch support and Configurable Complications") is a working host
  for it: `Trio Watch App Extension/Devices/WatchCGMHost.swift` (281
  lines), `WatchDeviceManagers.swift` (110 lines), the Bluetooth wake
  handling in `App/TrioWatchAppDelegate.swift`, and the reading-source
  rule in `State/WatchState.swift`. It credits LoopKit/Loop#2545 as its
  model (still open, "SportMode: Loop changes needed to run autonomously
  on the watch"). Loop's own "Read a G7 directly on the watch" is #2605,
  merged 2026-10-24. I checked the titles and states of the Loop PRs,
  not their code.

Our pinned kit is not enough on its own. It has the `displayType`
parameter (93a682f) but `G7CGMManager.init?(rawState:)` rebuilds the
sensor with the default `.phone`, so a relaunched watch would
authenticate into the phone's slot; it has no watchOS target; and its
stock "rescan after every disconnect" is what upstream found does not
work on a watch (section 3.3).

So the work is a submodule bump plus a port of Trio's host into
BioKernel's much smaller watch app.

## 3. How it works

### 3.1 Sensor slots

A G7 keeps one slot per display type and names the type in the last
byte of the authentication challenge (`G7DisplayType`: phone 2, watch 3,
receiver 4). A phone and a watch can both hold a session; two phones
cannot. The watch runs its own EC-JPAKE exchange with the 4-digit code,
gets its own key, and makes its own Bluetooth bond. Nothing of the
phone's key or CoreBluetooth identifier is reused.

Consequences:

- It works whether the phone reads directly or eavesdrops on the Dexcom
  app. The watch always reads directly (`G7CGMManagerState.adopted(from:)`
  forces `.direct` and `.watch`).
- The Dexcom watch app cannot read the same sensor at the same time. The
  kit's settings footer says so.

### 3.2 What the phone hands over

`G7CGMManagerState.sharedState` is three fields: `sensorID`,
`activatedAt`, `pairingCode`. The host wraps it in LoopKit's
`SharedDeviceConfiguration` and sends it to the watch only while
`isConfigurationSharingEnabled` (the user's switch) is true.

When the phone eavesdrops it has no code, so the kit's settings section
shows a 4-digit entry field under the switch
(`G7SettingsView.watchDirectReadSection`, `setWatchPairingCode(_:)`).

### 3.3 How the watch keeps a connection (from the kit, field-tuned)

Under `#if os(watchOS)` the kit's Bluetooth manager gives its connect
logic to `G7WatchAcquisition`. Its rules, each bought with a logged
outage per the commit notes (5db6301, 651c2a4, 4134099):

- One pending `connect` by known peripheral identifier per 5-minute
  burst. The system holds the request while the app is suspended and
  state restoration relaunches the app when the link comes up.
- After link-up the read takes about 3.5 s, the sensor closes the link,
  and then advertises for 20 to 24 s for its other displays. The kit
  holds the process with `ProcessInfo.performExpiringActivity` until
  35 s past link-up and only then issues the next `connect`. A connect
  made into that advertising tail is dropped by the sensor, watchOS
  counts it as a poor connection, and after enough of them it only
  connects at very high signal strength.
- `CBConnectPeripheralOptionStartDelayKey` does not seem to work on the
  watch, so the hold cannot be handed to the system.
- Scanning is only for bootstrap: with no identifier yet it scans until
  the sensor is found, which needs the app on screen for about one
  5-minute cycle; with an identifier and three missed bursts it does one
  330 s scan pass.
- The Bluetooth pairing request only appears with the app on screen. A
  pairing started in the background is refused at the next reading and
  the kit raises a `pairingUnfinished` alert until a reading clears it.
- Only one manager may exist at a time. Two centrals would share the
  restore identifier `com.loudnate.CGMBLEKit`; watchOS refuses the
  duplicate and the second central reports `.unsupported` for good. A
  new sensor or code is taken in place with `adoptConfiguration(_:)`.

What the kit expects from the host app (Trio's answers):

- Create the manager at every launch, including background relaunches,
  so the restore identifier is claimed. Same idea as
  `dev/backlog/ble-register.md`.
- Hold one `WKBluetoothAlertRefreshBackgroundTask` per wake for 25 s
  and complete the rest on arrival (WatchKit delivers one per Bluetooth
  message, dozens a second during pairing).
- Schedule a background refresh 60 s after each reading as a backstop
  that calls `fetchNewDataIfNeeded`, in case the app was frozen before
  the next connect went in. Also call it when the scene becomes active.
- Persist the manager's raw state on `cgmManagerDidUpdateState`.

### 3.4 Platform facts checked locally

- watchOS 27 SDK headers: `CBCentralManagerOptionRestoreIdentifierKey`,
  `centralManager(_:willRestoreState:)` and
  `registerForConnectionEvents` are all available on watchOS;
  `WKBluetoothAlertRefreshBackgroundTask` is watchOS 9 and later.
- Trio's watch `Info.plist` declares `UIBackgroundModes` =
  `bluetooth-central` (not `WKBackgroundModes`), and Trio ships no
  watch-side `NSBluetoothAlwaysUsageDescription`.
- The kit and LoopKit watch targets need watchOS 10.6. Ours is 11.0.

See section 10 for what Apple documents about these.

## 4. UX

### 4.1 Turning it on

1. Phone: CGM settings, Dexcom G7, new "Apple Watch" section, switch
   "Read on Apple Watch". The section is the kit's own UI and appears
   once our CGM delegate answers `supportsWatchDirectRead` with true and
   a paired watch has the app installed.
2. Only if the phone eavesdrops on the Dexcom app: type the sensor's
   4-digit code in the field under the switch.
3. Watch: open BioKernel and keep it on screen until the first reading,
   up to about 5 minutes. Accept the Bluetooth pairing request if the
   watch shows one.
4. From then on the watch reads in the background.

### 4.2 Every new sensor

Steps 2 and 3 repeat, because a new sensor means a new code, a new key
and a new bond. This is the real recurring cost of the feature: once per
sensor, the watch app has to be open on the wrist for one cycle. Until
then the watch shows "Pairing: keep BioKernel open" and falls back to
the phone's readings.

Upstream's own count (kit PR #139, still open): watchOS showed the
pairing request 6 of 6 times with the app on screen and 0 of 24 times
from the background. That PR makes the kit wait for the app to be on
screen before it starts a new sensor's pairing.

Worth testing: whether a running workout session (which keeps the app
frontmost) is enough for the pairing request to appear with the wrist
down.

### 4.3 The watch screen

Today `GlucoseView` shows IoB, glucose with an age chip, and the
15-minute prediction, all from the phone's last application context.

Proposed:

- **Glucose** comes from whichever source is newer, using Trio's rule:
  show the watch's own reading while it is fresh (5 min 30 s) or newer
  than the phone's newest by more than 60 s, otherwise the phone's.
- **Source glyph** next to the age chip: `applewatch` or `iphone`.
- **Age chip** unchanged (green under 6 min, yellow under 12, red).
- **Chart**: the watch's own readings plus the phone's where the watch
  has none (Trio drops a phone reading within 150 s of an own reading).
- **IoB and Pred** are computed on the phone. Today they keep showing
  the last value forever, which becomes misleading the moment the watch
  can outlive the phone link. Replace them with "-" once the phone's
  context is older than about 10 minutes. This is also the honest signal
  that nothing is dosing: the watch reading glucose does not mean the
  loop is running.
- **Status line** in place of the age chip when no reading is coming and
  something needs doing: "Sensor code needed", "Pairing: keep BioKernel
  open", "Warmup 12m", "Sensor failed", "Sensor expired".

### 4.4 Alerts

Today the only watch alert is a haptic during a workout when the phone's
prediction goes from in range to out of range
(`GlucoseAlertManager.handleStateUpdate`). With the phone away there is
no prediction, so the feature would be silent exactly when it matters.

Recommended first cut: while a workout is running and the phone's
context is stale, fire the same haptic when the watch's own reading
crosses the phone's low or high threshold. That needs the two thresholds
added to the application context. Alerts outside workouts (local
notifications, as Trio's `WatchAlarms` does) can wait for a decision.

### 4.5 Turning it off, and what else the user sees

- Switch off on the phone: the watch deletes its manager, lets go of
  the sensor and shows phone readings only.
- The phone's G7 screen, the loop, HealthKit and exports are unchanged.
- The watch's readings are for display. They are not written to
  HealthKit (the phone writes them after it backfills) and not sent to
  the phone.

### 4.6 Not in the first cut

- A glucose complication. `LauncherWidget` is only a launcher today. A
  watch that reads on its own makes a real complication worthwhile, but
  it needs an app group between the watch app and the widget extension
  and has its own reload budget. Trio did this in the same PR; it is
  separable.
- Watch to phone relay or wake (section 9).

## 5. Code and architecture path

### Phase 0: submodule bump to Trio dev's pins (prerequisite, largest piece)

The watch-capable kit needs LoopKit 15324ca4 (that commit is the one
that adds `ShareableDeviceControl`), and the pump and CGM kits have to
move with LoopKit:

| Submodule | Ours | Trio dev | Commits | Relation |
|---|---|---|---|---|
| LoopKit | ff8c30e2 | 15324ca4 | 977 | diverged (merge base 2026-10-22) |
| G7SensorKit | f455451 | b44b00b | 85 | diverged (different branch) |
| OmnipodKit | 0c6d68b | 4aee9d3 | 82 | ancestor |
| CGMBLEKit | 776543f | 3534c4d | 45 | ancestor |
| dexcom-share-client-swift | ff0d714 | e7eda40 | 40 | ancestor |
| RileyLinkKit | 049f0d5 | 52a652c | 15 | ancestor |
| LoopAlgorithm | 7ef6724 | e3f5e3c | 8 | ancestor |

LoopKit changes that reach BioKernel, read from the diff and not yet
compiled:

- `NewGlucoseSample.quantity` and `DoseEntry.scheduledBasalRate` are
  `LoopQuantity`, not `HKQuantity`. BioKernel has 25 `HKQuantity` uses in
  9 files.
- `DoseEntry.init` gains a required `decisionId:`. BioKernel and its
  tests construct `DoseEntry` in 39 places.
- `enactBolus` and `enactTempBasal` gain `decisionId:`
  (`LoopKitSupport/ManagerExtensions.swift:85-103`).
- Delegate methods became async: `cgmManagerWantsDeletion`
  (`DeviceDataManager+CGM.swift:63`), `pumpManagerWillDeactivate` is now
  `pumpManagerWantsDeletion` (`DeviceDataManager+Pump.swift:187`),
  `issueAlert`, `retractAlert`, and the alert lookups are
  `async throws` instead of completion handlers.
- `CGMManager.delete()` and `PumpManager.delete()` are async and replace
  `delete(completion:)` and `prepareForDeactivation`.

This bump is worth doing regardless of the watch. The kit commits in
between are aimed at the reconnect stalls already seen on the phone:
"Reissue the connect at power-on after a restore" (#134), "Keep the app
running from link-up until the reconnect is lodged" (#135), "Handle
restored peripherals once Bluetooth is on" (#147), "Rescan after a 2 s
sleep" (#149). It should be validated as its own step with a normal
closed-loop period on the phone before any watch work starts.

### Phase 1: phone side (small)

- `MosCgmManagerDelegate`: add `supportsWatchDirectRead(for:)` returning
  true. That alone makes the kit's settings section appear.
- `WatchCommsShared/WatchComms.swift`: two optional keys in the payload,
  a Bool for "watch reads sensor" and a `Data` holding the
  property-list-encoded `SharedDeviceConfiguration`. Build it with
  `asOf: .distantPast` as Trio does, so an unchanged sensor does not
  change the payload.
- `LocalWatchComms.updateAppContext()`: read the export from the CGM
  manager. `DeviceDataManager` is built after `LocalWatchComms`, so pass
  a provider closure the way `glucoseAlertsService` is passed today.
- Two gaps in the current send path:
  - `updateAppContext()` returns early when there is no reading in the
    last 3 hours, which is exactly the state right after a new sensor is
    paired. The configuration has to go out anyway, so the glucose
    fields become optional or the configuration travels separately.
  - It is only called after glucose and insulin writes. It also needs to
    fire when the export changes (switch toggled, new sensor, code
    saved), from `cgmManagerDidUpdateState`.

### Phase 2: watch target build (small, fiddly)

- Link and embed the watchOS `LoopKit.framework` and
  `G7SensorKit.framework` in "BioKernelWatch Watch App". Both projects
  are already in `MetabolicOS.xcworkspace`; Trio's watch target links
  exactly these two.
- `BioKernelWatch-Watch-App-Info.plist`: put `bluetooth-central` in the
  `UIBackgroundModes` array that is already there, empty.
- No submodule edits are needed for this.

### Phase 3: watch host (medium, mostly a port)

- A `WatchCGMHost` equivalent, built in `BioKernelWatch_Watch_AppApp.init`
  next to `WorkoutManager` and `StateViewModel` and passed by
  constructor like the rest, not a singleton. It restores the saved
  manager at launch, adopts or drops the phone's configuration when a
  context arrives, implements `CGMManagerDelegate`, and publishes
  readings and sensor status.
- For a changed sensor, call `adoptConfiguration(_:)` on the existing
  manager. Trio's host still removes and rebuilds; the kit's in-place
  path (#128) is newer and avoids the duplicate-central trap.
- Storage: the manager's raw state in `UserDefaults`, as Trio does. Keep
  the configuration out of `appState.json`.
- `WatchAppDelegate.handle(_:)`: today it completes every task that is
  not a WatchConnectivity task at once. Add the 25 s hold for
  `WKBluetoothAlertRefreshBackgroundTask` and the backstop
  `WKApplicationRefreshBackgroundTask`.
- A small rolling log file for the kit's `[g7-watch]` lines, with a way
  to pull it to the phone. The phone-side device log sink is still a
  FIXME (`DeviceDataManager+CGM.swift:33`), and
  `g7_sensor_kit_fix.md` shows what its absence costs.

### Phase 4: watch UI and reading-source logic (small to medium)

- `StateViewModel` gains the watch's own readings and the
  source-selection rule from section 4.3. Put the rule and the payload
  parsing in `WatchCommsShared` as pure functions: that folder is
  already compiled into the phone target, so `BioKernelTests` can cover
  them without a watch test target.
- `GlucoseView`, `GlucoseChart`, `GlucoseAlertManager` changes per
  section 4.

### What was considered and set aside

- **Our own watch client on the current pin** with
  `displayType: .watch`. Avoids the LoopKit bump but re-earns every fix
  in section 3.3 on our own, and needs kit edits anyway for the restore
  path.
- **Making the watch a second source for the phone's loop.** Out of
  scope on purpose; see section 6.

## 6. Security notes

- **Dosing inputs do not change.** Watch readings stay on the watch.
  The loop's trusted inputs are still the phone's own sensor session.
  If a relay is ever added it should wake the phone, not feed it values.
- **A second holder of sensor credentials.** The pairing code crosses
  WatchConnectivity inside the application context and sits, with the
  watch's own key, in the watch app's `UserDefaults`. Same storage class
  as the phone's manager state today.
- **Calibration.** A direct-mode display can send a calibration, and
  calibration changes the readings the phone doses on. Whether the
  sensor accepts one from the watch slot is unknown; assume yes. The
  watch host must not expose or call `calibrate`.
- **One more always-on Bluetooth client on the sensor**, in a slot the
  Dexcom watch app would otherwise use.

## 7. Testing

- Phase 0: existing unit tests, a simulator build, then a normal
  closed-loop period on the phone.
- Unit tests for the pure pieces: payload with and without the
  configuration keys, source selection (own fresh, own stale, phone
  newer, neither), stale IoB and Pred, threshold alert gating.
- On the wrist, in order: first pairing with the phone reading directly;
  the same while eavesdropping; an hour with the phone in airplane mode;
  a watch reboot; switch off and on; a sensor change. Trio's bar was 33
  of 33 bursts after the hold was added.
- Battery: watch drain over a day with it on versus off. Each reading
  costs a wake of 35 s or more.

## 8. Risks and unknowns

- **The LoopKit bump** is the largest and least bounded step.
- **Apple's documented budget does not match how this works.** Apple
  documents five background scan or timely-alert opportunities per
  rolling 24 hours. Loop and Trio read every 5 minutes anyway by using a
  pending connect instead of a characteristic alert. Nothing from Apple
  says connect-completion wakes are exempt, so this rests on observed
  behaviour that a watchOS update could change (section 10).
- **Churn.** The watch path is weeks old; the kit took fixes #119
  through #149 in the last month and has three more open (#137, #139,
  #151). #151 follows a LoopKit rename of the configuration-sharing
  types, so the names in section 3.2 and Phase 1 will change at the next
  bump.
- **Per-sensor foreground pairing** (section 4.2) may be more friction
  than it sounds.
- **Battery**, unmeasured here and not reported upstream.
- **Which mode the phone runs** decides whether the code has to be typed
  on every sensor.
- **Watch hardware**: background Bluetooth needs Series 6 or later.
- **The backstop refresh** leans on background app refresh, which Apple
  says is only dependable with a complication on the active watch face.
  `LauncherWidget` on the face may be doing real work here.

## 9. Possible follow-ups

- **Glucose complication** fed by the watch's own readings.
- **Watch as a watchdog for the phone.** The two incidents in
  `g7_sensor_kit_fix.md` and `shortcuts-wake.md` were a phone app that
  nothing woke. A watch that still gets readings could message the phone
  app to wake it. `sendMessage` from the watch does wake the iOS app in
  the background, but only when the phone is reachable, and Apple says
  the watch sees it as reachable only in the foreground or at high
  background priority such as a workout session. `transferUserInfo`
  queues and is delivered later. Whether a Bluetooth background wake
  counts as high priority is not documented and needs an experiment.
- **Trio is going further.** Trio PR #1843 (open since 2026-12-05,
  "Dexcom app on the phone and Trio reading the G7 on the watch, side by
  side") reportedly sends the watch's readings to the phone, which
  stores them and loops on them. I checked its title and state only.
  That is the relay section 6 rules out for now; it would be a separate
  decision with its own safety review.

## 10. Platform research

Gathered by a research pass over Apple's and Dexcom's pages and the
upstream repositories on 2026-12-11. I spot-checked the pull request
states with `gh`; the rest I have not re-read myself.

### 10.1 What Apple documents

- The background mode is `UIBackgroundModes` = `bluetooth-central`.
  `WKBackgroundModes` only lists workout and extended-runtime values.
  https://developer.apple.com/documentation/watchkit/using-background-tasks
- From watchOS 9, on Series 6 or later, the system can keep a connection
  after suspending the app, and a subscribed characteristic change wakes
  it with `WKBluetoothAlertRefreshBackgroundTask`.
- Budget: "five background-scan or timely alert opportunities in a
  rolling 24-hour window", refilled when the user launches the app.
  https://developer.apple.com/documentation/watchkit/wkbluetoothalertrefreshbackgroundtask
- After a disconnect the app briefly gets background runtime to call
  connect again. Repeated disconnects at the edge of range shrink the
  range at which the watch reconnects. Runtime per event is "very
  short"; no number is given. Two Bluetooth connections per app.
  https://developer.apple.com/videos/play/wwdc2022/10135/
- Background scanning is allowed but budgeted, needs a service UUID, and
  cannot report duplicates. Apple's advice is to scan, first-connect and
  pair in the foreground.
- Periodic work belongs in background app refresh, which needs a
  complication on the active face to be dependable.
- The restore identifier and `willRestoreState` are listed for watchOS,
  but the relaunch rules technote (TN3115) is written for iOS only.
- WidgetKit: about 40 to 70 timeline reloads a day for a widget that is
  viewed often; reloads while the app is in the foreground are free.
  https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date
- WatchConnectivity: `sendMessage` from the watch wakes the iOS app in
  the background, but needs `isReachable`, which is true on the watch
  only in the foreground or at high background priority (a workout
  session is the example given).
  https://developer.apple.com/documentation/watchconnectivity/wcsession/isreachable
- No new watch Bluetooth background mode appears in the watchOS 10, 11,
  26 or 27 release notes.

### 10.2 What Dexcom documents about its own direct-to-watch

- Series 6 or later, watchOS 10 or later.
- Three Bluetooth channels on a G7: smartphone, smartwatch, receiver.
  One smartwatch per sensor.
  https://www.dexcom.com/en-ca/faqs/g7/how-many-devices-with-direct-to-watch
- Each new sensor starts on the phone; the watch then pairs "within 5
  minutes" with its own Bluetooth pairing prompt, and a missed prompt
  comes back 5 minutes later. No code entry on the watch is mentioned.
  https://www.dexcom.com/en-gb/faqs/view-dexcom-g7-glucose-on-smartwatch
- The watch backfills up to 6 hours (the phone and receiver 24).
- No watch-to-phone relay is documented.

### 10.3 What upstream reports from the field

- One pending connect per 5-minute burst; its completion wakes or
  relaunches the app. On a Series 9 with the phone's Bluetooth off, "the
  watch read every window in the background". No special entitlement.
  https://github.com/LoopKit/Loop/pull/2605 and
  https://github.com/LoopKit/G7SensorKit/pull/80
- Failed links are counted: five in about 5.8 hours made the watch
  connect only above -70 dBm.
- Also reading a G7 directly from the watch: xDrip4iOS 7.2.0
  (2026-10-20). DexKit says it does not support it.

### 10.4 Not verified by anyone I could find

- Whether connect-completion wakes are exempt from the 5-per-24-hour
  budget. Field reports say they are; Apple does not say.
- Relaunch after a watch reboot or after the system terminates the app.
- Whether a Bluetooth background wake makes the phone reachable for
  `sendMessage`.
- Watch and sensor battery cost.
- Two unanswered Apple forum reports cut against the optimistic reading:
  Bluetooth dropped after about 3 minutes 20 seconds in the background
  despite a workout session, and on watchOS 26.2 background Bluetooth
  never came back once the budget ran out.
  https://developer.apple.com/forums/thread/844843 and
  https://developer.apple.com/forums/thread/809670

## 11. Open questions

1. What is the main use: workouts without the phone, an independent
   always-on display, or resilience for the phone? It decides whether
   alerts outside workouts and the complication belong in the first cut.
2. Is the Phase 0 bump to Trio dev's pins acceptable as the first step,
   on its own branch, before any watch work?
3. Does the phone currently read the G7 directly or eavesdrop on the
   Dexcom app? If eavesdropping, the code is typed on every sensor.
4. IoB and Pred when the phone is away: dash them out at 10 minutes, or
   keep the last value with an age?
5. Is the Dexcom watch app in use today? It loses the sensor when this
   is on.
