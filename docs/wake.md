# Waking the iPhone

When HealthPane comes to the front on the Mac, at launch or when you switch to it, it asks the iPhone to sync now instead of waiting for iOS's next background wake. It does this two ways at once, so their reliability can be compared, and either can be switched off:

- **iCloud.** The Mac writes one record in your private iCloud database, and CloudKit sends the iPhone a silent push. There's no server to run, but both devices must be on the same Apple Account.
- **Relay.** The Mac asks your self-hosted relay, which sends the iPhone a silent push through Apple's push service (APNs). It works with any Apple Account, but the relay needs an APNs key.

Neither push carries Health data. The iPhone wakes and runs its normal sync, which seals everything before it leaves the phone (see [security.md](security.md)).

The code is in `HealthPaneKit/Sources/HealthPaneSync/CloudKitWake.swift` (the iCloud side, the 10-minute limit and the wake log), `Apps/MacShared/MacWake.swift`, and the "Wake-ups" part of `Apps/iPhone/PhoneModel.swift`.

## How each path works

### iCloud

- **The iPhone sets up** in the foreground, once Health access has been asked for and a Mac is paired, and only after iOS has given it a push token: when a path isn't ready yet or the token changed since the relay took it (`WakeSetupPolicy`). Background launches don't set up. Each save replaces what's there, so repeating the setup is harmless and repairs a subscription iCloud has dropped.
  1. It creates a custom zone, `Wake`, in the private database of the apps' iCloud container (`iCloud.` and your `BUNDLE_ID_PREFIX`, then `.HealthPane`). A custom zone is required, because the private database's default zone never fires database subscriptions.
  2. It writes the `WakeRequest` record (`wake`) if it doesn't exist yet, so the record type exists before the subscription names it.
  3. It saves a `CKDatabaseSubscription` (`wake`) limited to record type `WakeRequest`, with `shouldSendContentAvailable` and no alert, badge or sound. A silent push needs no notification permission.
- **Why the record type matters:** a database subscription fires for changes in *every* custom zone, so a separate zone alone wouldn't keep envelope writes by `CloudKitTransport` from waking the phone. The record type is what does that.
- **The Mac** overwrites that one record with `requestedAt` set to the current time. It uses the `.allKeys` save policy, which doesn't compare change tags, so the Mac never has to fetch the record first.
- **The phone** recognizes the push with `CKNotification(fromRemoteNotificationDictionary:)` and its subscription ID. CloudKit's push names the subscription but carries no field values, so the phone reads the record to learn when the Mac asked.
- **Cost:** nothing for the developer. The record is a few bytes in your own iCloud storage.
- **Unsigned builds:** `CKContainer(identifier:)` stops the app with a trap when the build lacks the iCloud entitlement. CI, `CODE_SIGNING_ALLOWED=NO` and demo builds all lack it. So the container is only created inside a call, never at launch, and never in demo mode.
  - On the Mac, the call first reads the app's own entitlements (`SecTaskCopyValueForEntitlement`), and reports "isn't signed with iCloud" instead.
  - iOS has no public way to read them, so the iPhone only touches CloudKit after it has a push token. The token needs the push entitlement, which ships with the iCloud one.
- **Reported as unavailable, in words, not as errors:**
  - a missing account, a restricted or not-signed-in iCloud, or a missing entitlement;
  - on the Mac, an iPhone that hasn't set up yet (the zone doesn't exist).

### Relay

- **The iPhone** gives its push token to the relay (`PUT …/push-token`) after pairing and whenever the token changes, since iOS can change it; a token handed over in the background is registered as soon as the setup running then ends, or at the next foreground. Setups run one at a time, and one asked for while another runs goes after it with the latest token, so an older token can't reach the relay after its replacement. Debug builds register it as `development` (Apple's sandbox); Release builds, which TestFlight and the App Store use, register it as `production`.
  - A Release build installed straight from Xcode gets a sandbox token but registers it as production, so the relay's pushes to it fail. Run Debug from Xcode.
- **The Mac** calls `POST …/wake`. The relay sends `{"aps":{"content-available":1},"healthpane":{"source":"relay","sentAt":<unix seconds>}}` to each phone in the dataset.
- **Two answers aren't failures:**
  - "no push key" (501) means the relay isn't set up for this;
  - 429 means it sent a wake moments ago, so it skips this one.
- **Cost:** APNs is free. The relay needs an APNs key from a paid Apple Developer account. See [relay.md](relay.md) and [self-hosting.md](self-hosting.md#waking-the-iphone-optional).

### On the iPhone

`application(_:didReceiveRemoteNotification:)` works out which path the push came from, logs it, and runs the usual full sync (`syncInBackground(changed: nil)`). The sync joins one already waiting, as Health's own wakes do.

The handler answers iOS within 25 seconds, under iOS's limit of about 30. A sync that needs longer carries on in its own background time, and the log records when it finishes.

## Limits

- **iOS rations silent pushes.**
  - It gives each app a small, unpublished budget and quietly stops delivering once it's spent.
  - So each path wakes the iPhone at most once every 10 minutes, however often the Mac app comes to the front. Only an attempt that went out (or a relay skip) counts; a failure can be retried at once.
  - The times are kept across launches, so quitting and reopening doesn't spend more.
- **Some pushes never arrive:**
  - after you swipe HealthPane away in the app switcher, until you open it again;
  - often in Low Power Mode;
  - sometimes when iOS judges the battery or the app's use doesn't warrant it.
- **A locked iPhone can't read Health data.** A wake while it's locked only sends what is already waiting, and the log shows its sync as not finished.
- **No Health data travels in either push.** The relay's push says only that it came from the relay and when; CloudKit's record holds only a time.

## Comparing the two

- **iPhone, Wake-ups section:**
  - when each path last woke the phone, and whether it is ready (or why not);
  - under **Recent wake-ups**, the last 200, with a search and filters by the way it came and whether its sync finished, each with its path, when it arrived, how long it took (when the send time is known), and whether its sync finished.
- **Mac, Settings › Devices › Wake iPhone:**
  - a switch for each path, both on by default;
  - each path's last attempt in words, such as "Sent 2 minutes ago", "Your relay has no Apple push key", or "iCloud isn't available: …".

To test one path alone, switch the other off, wait 10 minutes after the last wake, then bring HealthPane to the front on the Mac. Over a few days, compare which path arrives more often and faster. A wake the Mac sent but the phone never logged was dropped by iOS or the network.

## Setting it up (self-built apps and forks)

These steps are done in Apple's portals and on the devices. Nothing in this repository does them.

1. **Turn on iCloud with the container for each app ID**: your prefix followed by `.HealthPane.Receiver` (HealthPane Receiver) and `.HealthPane.iPhone` (iPhone), and by `.HealthPane` for HealthPane for Mac.
   - Use the container `iCloud.<your prefix>.HealthPane`, with the CloudKit service.
   - `project.yml` already asks for the entitlements, plus push (`aps-environment`) on the iPhone. With automatic signing, Xcode may need the iCloud capability ticked once in Signing & Capabilities so it registers the container and updates the profiles. Then run `xcodegen generate` again so the project matches `project.yml`.
2. **Create the schema in development:** run a signed Debug build on the iPhone once, paired and with Health access asked for. Its setup creates the `Wake` zone and the `WakeRequest` record type with its `requestedAt` field.
3. **Important: deploy the schema to production in CloudKit Console** (Schema › Deploy Schema Changes) before any TestFlight or App Store build. The production environment doesn't create record types on its own. Without this step, iCloud wake-ups work from Xcode and fail only in TestFlight.
4. **Use the same Apple Account in iCloud on the Mac and the iPhone.**
5. **Important: run both apps against the same CloudKit environment.** Development and production are separate databases, chosen by how each app is signed. Builds run from Xcode use development; TestFlight and App Store builds use production.
   - Both from Xcode, or both from TestFlight, works.
   - A TestFlight iPhone with a Mac run from Xcode doesn't. The Mac writes to development, the phone listens in production, and nothing arrives, though the Mac still says "Sent".
   - To test a TestFlight iPhone against a Mac built in Xcode, give the Mac `com.apple.developer.icloud-container-environment: Production` in `project.yml`. This is not yet verified: check that the Mac's development profile allows it.
6. **For the relay path:** give the relay an APNs key, as in the "Waking the iPhone" section of [self-hosting.md](self-hosting.md#waking-the-iphone-optional).

The iPhone's push entitlement is `development` in `project.yml`. When Xcode exports a build for TestFlight or the App Store, it signs it with the distribution profile's `production` value instead, so there is nothing to change by hand.

## Forks

Set `BUNDLE_ID_PREFIX` in `project.yml` to a prefix of your own and run `xcodegen generate`. Every bundle ID and the container follow from it: each app's entitlement grants the container, and its Info.plist names it (`HealthPaneCloudContainer`) for `CloudKitWake` to read. Then follow the setup steps with your own app IDs.
