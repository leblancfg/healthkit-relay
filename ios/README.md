# Health Relay (iOS)

SwiftUI app, iOS 17+. Reads HealthKit, uploads to a healthkit-relay server.

## Build

Requirements: Xcode 16 or newer, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and a
paid Apple Developer Program membership (HealthKit and background delivery need it; a free
personal team cannot sign HealthKit apps).

1. `cp Config/Local.xcconfig.example Config/Local.xcconfig` and set:
   - `HKR_TEAM_ID`: your Team ID (developer.apple.com › Membership).
   - `HKR_BUNDLE_ID`: a bundle identifier of your own, e.g. `com.yourname.healthkitrelay`.
2. `xcodegen generate` (or `make ios-project` from the repository root).
3. Either open `HealthKitRelay.xcodeproj` and run on your iPhone, or from the command line:

   ```sh
   xcodebuild -project HealthKitRelay.xcodeproj -scheme HealthKitRelay -configuration Release \
     -destination generic/platform=iOS -derivedDataPath build -allowProvisioningUpdates build
   xcrun devicectl device install app --device <device id> \
     build/Build/Products/Release-iphoneos/HealthKitRelay.app
   ```

   Automatic signing registers the App ID with the HealthKit capability and creates the
   provisioning profile; Xcode must be signed in to your developer account
   (Settings › Accounts). The iPhone needs Developer Mode on (Settings › Privacy &
   Security) and must trust the Mac.

`Info.plist`, the entitlements file and the Xcode project are generated from
`project.yml`; edit that, not the generated files.

### Data types come from the SDK

Every build runs `Scripts/gen-health-types` (Python 3, standard library; Xcode ships it), which
parses `HealthKit.framework/Headers` of the active SDK and rewrites
`HealthKitRelay/Generated/SDKHealthTypes.swift`: each `HK…TypeIdentifier` constant with the
iOS version it appeared in, Apple's documented unit (quantities) or value enum (categories),
the class methods that build types without identifiers (workouts, routes, ECGs...), and the
case names of every HealthKit enum. At run time each type is built from its identifier
string through the Objective-C runtime, so a type the running iOS lacks is skipped rather
than crashing. To see what a new Xcode adds: build, then `git diff` the generated file.

The app asks for everything in one sheet. HealthKit's own rules shape it: types
needing a companion are requested together (routes with workouts, heartbeat series with HRV),
and correlations and medication dose events are read through their parts. Types granted
object by object (vision prescriptions, medications, CDA documents) and Health Records are
not part of it: each is one tap under **Advanced**, since their sheets can be slow, lead to
Apple's provider setup, or never come when Health has nothing to list, and an app cannot
see beforehand whether there is anything to pick.

### Health Records

The App Store build reads no clinical data: Health Records (FHIR) and CDA documents are
left out. A build of your own reads them with three changes: `HKR_SWIFT_CONDITIONS =
HKR_HEALTH_RECORDS` in `Config/Local.xcconfig`, and in `project.yml` the entitlement
`com.apple.developer.healthkit.access: [health-records]` and the usage string
`NSHealthClinicalHealthRecordsShareUsageDescription` (both are there, commented out).
Automatic signing then adds the Clinical Health Records capability to your App ID. Health
Records show up under **Advanced** as an opt-in row.

HealthKit raises Objective-C exceptions, not errors, for some types and queries (an observer
query for vision prescriptions, for one). Every query is created and run inside an
exception guard (`HealthKitSafe.swift`), so such a type is skipped and logged, never fatal.

## Use

1. **Set up**: open your server's setup page (`https://<server>/setup`) on a computer and
   scan its code with the iPhone's Camera, then tap **Open in Health Relay** (on the iPhone
   itself, tap the page's button). Or run `healthkit-relay pair` on the server and scan the
   code it prints. **Enter Server Details Instead** takes the server address and the setup
   code shown under the QR code (or the admin token, which the app swaps for a token of its
   own).
2. Health asks once what Health Relay may read: select everything, then confirm. The app
   asks again by itself only when an update brings data types the sheet never showed.
3. The first sync uploads all history, which can take a while; keep the app
   open (on iOS 26 and later, a long sync started with a tap goes on outside the app, with
   iOS showing its progress). After that the app syncs in the background several times a
   day; open the app to sync right away. iOS picks the moments: HealthKit background
   delivery when new data arrives (asked at once for heart rate, steps, active energy,
   walking distance and sleep, at most hourly for the rest; iOS keeps steps to hourly), the
   background app refresh (asked for
   every 15 minutes, run when iOS sees fit), a processing task while the iPhone charges, a
   sync for about 30 seconds after you leave the app, a wake when an upload left under way
   finishes, and the first unlock after a sync was skipped while locked. Health data is
   locked while the iPhone is locked, so background syncs happen after an unlock. Low Power
   Mode and force-quitting the app hold them back. **Sync Now** (or pulling down) syncs at once.
4. **Widget** (optional): add **Health Relay** to the Home Screen (small or medium) or the
   Lock Screen. It shows when the last upload reached the server and whether the server
   answers, and its **Sync** button syncs without opening the app. Each time it refreshes
   while the iPhone is unlocked (on the Home Screen, as it comes into view), it also sends
   what is new itself, for a few seconds.

The main screen shows only how syncing goes. **Advanced** (the gear) has the server and
this iPhone's pairing, which data types are read, the types shared item by item and a
diagnostic log (steps and counts, no health values). **Erase Server Data and Start Over**
asks once, then has the server permanently delete everything this iPhone uploaded
(`DELETE /v1/data`) and sends all Health data again from scratch. The app resets its sync
positions only once the server confirms the erase; a server too old to erase (404 or 405)
gets a message to update it, and nothing changes.

### Widget

The widget extension (`HealthRelayWidget/`) shows:

- the app's last upload and state, which the app writes to a Keychain group shared with the
  widget, `<team>.<bundle id>.shared` (`WidgetSnapshot`: times, counts, the server's address;
  no Health data), asking WidgetKit to reload only when what the widget shows changes. The
  app's own group stays first in its entitlement, so its own items (its copy of the token)
  keep going to a group the widget cannot read;
- whether the server answers, from the app's last status call or the widget's own check at
  each reload (`GET /v1/server`, no token, no redirect), whichever is newer. The widget
  reloads every 15 to 60 minutes while it is seen (WidgetKit's daily budget), so a server
  that stops answering, say a VPN turned off, shows red within about an hour even when the
  app has not run;
- 12 hours without an upload in orange (a night locked is normal, Health is unreadable
  then);
- the **recovery score** (`Shared/Recovery.swift`, `Shared/RecoveryViews.swift`, build 17),
  when the server computes it: `GET /v1/recovery?days=5&tz=<the iPhone's zone>` with the
  widget's copy of the token, at most every 15 minutes, only while unlocked (the token is
  readable only then). The last answer stays in the extension's own `UserDefaults`, not the
  shared group, and is shown for up to 36 hours, locked or offline. A `404` (an older server,
  or no query API) means no score: the widget asks again 6 hours later and meanwhile shows
  the status layouts. With a score, the medium widget shows it with its zone, a 5-day
  sparkline on a fixed 0 to 100 scale (zone lines at 40 and 20, a gap for a day without a
  score) and HRV, sleeping heart rate and sleep against their baseline, then the sync status
  as a footer; small: score, zone and sparkline; Lock Screen rectangle: score and sparkline;
  line: score and zone. Colours only in full-colour rendering; tinted and Lock Screen
  rendering keep the shapes, and the zone is always written ("Good", "Fair", "Low"). The
  method: [docs/recovery.md](../docs/recovery.md).

**Sync from the widget** (`Shared/WidgetSync.swift`, build 16). A Home Screen widget is on
screen only while the iPhone is unlocked, and WidgetKit may reload a widget as it becomes
visible, so each timeline reload is a chance to read Health. The extension has the HealthKit
entitlement and reads with the app's authorization (an extension cannot show Health's sheet;
`handleAuthorizationForExtension` grants "both the app and its extensions"). At each reload it:

- skips at once when the iPhone is locked (the token copy is unreadable then, and HealthKit
  answers `errorDatabaseInaccessible`), when not set up, or before the app's first sync;
- reads only types the app already synced (they have a position) and only quantity and
  category samples, the frequent ones first (steps, heart rate, energy, distance, sleep...),
  the others in turn across reloads; workouts, routes, ECGs, documents, characteristics and
  first backfills stay with the app;
- reads pages of 100, starts no page after about 5 seconds or 1,500 items, drops a page over
  2 MB (the app sends it), and sends each page once (6 s timeout, no redirect) as trigger
  `widget`, `app_state` `extension`;
- runs once at a time, at most once a minute across the widget's instances, and asks for the
  next reload in 5 minutes when it stopped with work left (30 minutes otherwise; both are
  wishes within WidgetKit's budget).

The sync positions moved from Application Support files to the shared Keychain group
(`AnchorStore`, `PositionKeychain`: after first unlock, this device only), where both
processes reach them; the app moves its files there once at launch, epoch included. A
position moves only by compare-and-set: from the position the confirmed page started at,
in one `SecItemUpdate` that matches a digest of that value, and only while the connection and
the set of positions are the ones the run started with. Every stored position was reached
from a stored position by a page the server confirmed, so whichever process wins, no
position moves past data the server did not confirm; the loser's page was a duplicate,
which the server drops by sample UUID. The widget uploads with a copy of the address and
token in the shared group, readable only when unlocked (`WhenUnlockedThisDeviceOnly`); the app
writes it when it saves settings and at each start, and removes it on Disconnect. A new
install clears positions and that copy, which outlive the app in the Keychain.

**Sync** runs `SyncNowIntent`, a `LiveActivityIntent`: iOS runs it in the app's process,
launched in the background without opening the app, with the app's own full sync and upload
session. Widget buttons work only after an unlock, so Health is readable. The intent waits up
to 25 seconds for the sync, which then goes on in the background time iOS gives; batches
still under way go on in the system. The same action is in Shortcuts ("Sync Health Relay"),
where an automation can run it at set times. Batches and heartbeats name it `widget`.

What a widget cannot do: make iOS wake the app more often (WidgetKit runs only the
extension), or sync while the iPhone is locked, which is when Lock Screen widgets mostly
reload. Automatic signing registers the widget's App ID (`<bundle id>.widget`) with the
HealthKit capability; team-prefixed Keychain groups need no registration (an App Group would
have to be created in the developer portal, which an App Store Connect API key cannot do).

## Code

| File | |
|------|-|
| `Scripts/gen-health-types` | build step: every HealthKit type, unit and enum name from the SDK headers |
| `Generated/SDKHealthTypes.swift` | its output (regenerated on each build, committed so the project builds without it) |
| `HealthTypes.swift` | resolves the generated types on the running iOS, skipping unknown ones |
| `SampleEncoder.swift` | every HealthKit kind to wire JSON, with series and files in chunks |
| `Units.swift` | one pinned unit per quantity type; quantities to `{value, unit}` |
| `JSON.swift` | JSON values, typed metadata, NSKeyedArchiver archives |
| `Support/HKRObjC.m` | catches the Objective-C exceptions HealthKit raises for disallowed types |
| `HealthKitSafe.swift` | every query built and run inside that guard; streams, one-shot results, timeouts |
| `SyncEngine.swift` | authorization plan, main and per-object requests, anchored queries, activity summaries, characteristics, medications, lock handling |
| `BackgroundSync.swift` | observer queries and background delivery set up at launch, one sync shared by the wakes that arrive together, the background app refresh and the processing task while charging, continued syncs (iOS 26), syncs owed after a lock or failure, sync triggers, heartbeats |
| `BackgroundUploads.swift` | each batch written to a file; the background URLSession that finishes uploads after the app is suspended and moves their anchors once the server confirms; network status while the app runs |
| `Uploader.swift` | batched POST with retry and exponential backoff; heartbeats |
| `WireFormat.swift` | batches (wire format v2), source and device fields |
| `AnchorStore.swift` | (app and widget) sync positions in the shared Keychain group, compare-and-set, the move from files |
| `Settings.swift` | server URL and token in the Keychain; the widget's copy |
| `AppModel.swift` | setup from a link, the Health request, syncing on open, erasing and starting over |
| `Pairing.swift` | setup links, pairing, status and erase calls |
| `ServerAddress.swift` | moving to the server's preferred address once it answers as the same server |
| `AppDirectory.swift` | the app's data directories, out of backups |
| `PrivacyInfo.xcprivacy` | privacy manifest: no tracking, no collected data, the reasons for UserDefaults and file metadata |
| `WidgetBridge.swift` | the widget's snapshot from the app's state, widget reloads, the Sync button's sync |
| `Shared/WidgetState.swift` | (app and widget) the snapshot, what the widget shows, the widget's server check |
| `Shared/WidgetViews.swift` | (app and widget) the widget's views, rendered by the unit tests too |
| `Shared/SyncNowIntent.swift` | (app and widget) the Sync button and shortcut, run in the app's process |
| `Shared/WidgetSync.swift` | (app and widget) the widget's bounded sync: budget, pages from HealthKit, one-try upload |
| `HealthRelayWidget/` | the widget extension: timeline provider (sync and server check at each reload), privacy manifest |
| `ContentView.swift` | the main screen (status), first-run welcome, manual setup |
| `AdvancedView.swift` | server, data types, item-by-item types, maintenance |
| `HealthKitRelayUITests/` | the setup flow end to end on a simulator (`Scripts/ui-test`) |
