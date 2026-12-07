# HealthPane

HealthPane sends the data in the Health app on your iPhone to your Mac, end-to-end encrypted, and keeps it there in a SQLite file you can read.

This repository is the sync: the iPhone app, a Mac app that receives, the Swift package they share, and an optional relay you host yourself. HealthPane for Mac, the dashboard that draws the data, is a separate app and isn't here.

<p align="center">
  <img src="images/iphone.png" alt="The iPhone app after a sync: Synced, now, with Health data up to today and a Sync now button" height="460">
  &nbsp;&nbsp;&nbsp;
  <img src="images/mac-receiver.png" alt="HealthPane Receiver on the Mac: what it received, the data categories it holds and the batches that arrived this session" height="460">
  <br>
  <sub>The iPhone app and HealthPane Receiver, both showing demo data.</sub>
</p>

## How it works

<p align="center">
  <img src="images/how-the-sync-works.png" alt="The sync step by step: the iPhone reads the latest changes in Apple Health; each batch is sealed, encrypted with ChaCha20-Poly1305 and signed with P-256 ECDSA; it goes straight to the Mac over Wi-Fi, or waits on your own relay, which can't open it; the Mac opens and checks it, stores it in SQLite and sends a signed receipt, and only then does the iPhone say Synced" width="540">
</p>

1. You pair the iPhone with the Mac by scanning a code on the Mac's screen. What each device trusts comes from that code, not from the network.
2. The iPhone reads what changed in Health and sends it as small numbered batches. Each is sealed in an encrypted, signed envelope that only your paired devices can open.
3. The batches go straight to the Mac over your local network. With a relay, they wait there when the Mac is out of reach. The relay only ever holds sealed envelopes.
4. The Mac checks each envelope, applies it to its database, and answers with a signed receipt. The iPhone says "Synced" only once the Mac has said so.

HealthPane reads up to 195 kinds of Health data, depending on the iOS version and what you allow, and never writes to Health. It needs no account and has no analytics.

## Encryption

Each batch is encrypted with ChaCha20-Poly1305 under a 256-bit dataset key, with the envelope's header authenticated alongside, and signed by the iPhone with P-256 ECDSA.

The dataset key reaches a Mac sealed with HPKE (`P256_SHA256_AES_GCM_256`) and a 256-bit secret that only the QR code carries, new for each pairing; the Mac signs the code. Where both devices have it (iOS 26, macOS 26, Linux), the key is also protected with X-Wing (ML-KEM-768 with X25519), so the key stays closed to a quantum computer even if someone saw the pairing code.

The Mac answers every batch it receives directly with a receipt signed over its exact bytes, and the iPhone deletes its copy only then. Removing a device changes the dataset key, so it can't read anything sent after.

It uses CryptoKit on Apple platforms and `swift-crypto` on Linux. `Fixtures/envelope-v1.json` is a fixed test vector for checking another implementation.

The full protocol and threat model live in `docs/`:

- [How HealthPane syncs](docs/sync-format.md) and the [sealed envelope format](docs/envelope-format.md)
- [Pairing](docs/pairing.md) and [more than one device](docs/devices.md)
- [The direct link](docs/direct-link.md), the [relay API](docs/relay.md) and [hosting your own relay](docs/self-hosting.md)
- [Security](docs/security.md): what is protected, what an outsider can still see, and what isn't covered yet
- [Verify](docs/verify.md): checking that the Mac holds what Health holds
- [What is synced](docs/health-data.md), [the Mac's database](docs/mac-database.md), [syncing in the background](docs/background-sync.md), [waking the iPhone](docs/wake.md) and [diagnostics](docs/diagnostics.md)

## Reading the database

HealthPane Receiver stores every synced sample in one local SQLite file (`health.sqlite`, see [docs/mac-database.md](docs/mac-database.md) for its folder and schema). You can open it read-only from any SQL tool, Python, or export directly to CSV for Excel:

```sh
sqlite3 -readonly -header -csv health.sqlite \
  "SELECT datetime(s.start, 'unixepoch', 'localtime') AS recorded_at, s.value \
   FROM samples s JOIN names m ON m.id = s.metric \
   WHERE m.name = 'heartRate' ORDER BY s.start;" \
  > heart_rate.csv
```

## What's here

- `Apps/iPhone`: the iPhone app, with its Live Activity in `Apps/LiveActivity` (`Apps/SyncActivity` is shared by the two).
- `Apps/Receiver`: HealthPane Receiver, the Mac app. It pairs, receives and stores, and shows what arrived.
- `Apps/MacShared`: what a Mac app is built from: pairing, receiving, the relay, storage and the Settings panes.
- `Apps/Shared`: views the iPhone and Mac apps draw alike.
- `HealthPaneKit/`: the Swift package.
  - `HealthPaneSync`: the sync engine, batch format and transports.
  - `HealthPaneSecurity`: keys, sealed envelopes and pairing. CryptoKit on Apple platforms, swift-crypto on Linux.
  - `HealthPaneStore`: the Mac's SQLite database.
- `Relay/`: the relay server (Swift, Hummingbird and SQLite).
- `RelayWorker/`: the same relay for Cloudflare Workers (TypeScript).
- `Fixtures/`: a fixed envelope for checking other implementations.
- `Scripts/`: the generator for the catalogue of Health types.

## Building the apps

You need Xcode 27 or later. The iPhone app runs on iOS 17 and later, the Mac app on macOS 14 and later.

1. Give the apps identifiers of your own: set `BUNDLE_ID_PREFIX` in `project.yml` to a prefix you own, such as `com.yourname`. Every bundle ID, the iCloud container and the background task identifiers follow from it.
2. Set your team: add `DEVELOPMENT_TEAM: <your team ID>` under `settings: base:` in `project.yml`, or pick the team in Xcode for each target.
3. Run `xcodegen generate` ([XcodeGen](https://github.com/yonaskolb/XcodeGen)) to make the project again from `project.yml`.
4. Open `HealthPane.xcodeproj`, run `HealthPaneReceiver` on your Mac and `HealthPanePhone` on your iPhone, and scan the code the Mac shows.

HealthKit, push notifications and iCloud need a paid Apple Developer account. Waking the iPhone through iCloud needs the iCloud container; without it the apps still sync whenever the iPhone app runs.

To try the apps without Health data or a second device, launch either with the `-demoHealthData` argument. It uses made-up data and sends nothing to a real device.

## Tests

| Part | Command |
| --- | --- |
| The package | `swift test` in `HealthPaneKit/` (Swift 6.1 or later; on Linux, install `libsqlite3-dev` and `tzdata` first) |
| The relay | `swift test` in `Relay/` (Swift 6.2 or later) |
| The Workers relay | `npm install`, then `npm test` and `npm run check` in `RelayWorker/` |
| The Mac app's own logic | `xcodebuild test -project HealthPane.xcodeproj -scheme HealthPaneMacTests -destination 'platform=macOS'` |

## Privacy

HealthPane collects nothing: no account, no analytics, no telemetry, no tracking, and no third-party code in the apps. Your data goes only to the devices you pair. [PRIVACY.md](PRIVACY.md) says exactly what is kept where and who can see what.

## Disclaimer

HealthPane is not a medical device. It doesn't diagnose, treat or prevent anything, and nothing it shows is medical advice. Talk to a doctor about your health.

It copies data between your own devices and can fail to: a sync can be incomplete, late or wrong. Keep Apple Health as your source of truth, and don't rely on HealthPane for anything where a missing or wrong value could hurt you.

HealthPane is provided as is, without warranty, under the [MIT license](LICENSE). You use it at your own risk.

## Reporting a security problem

See [SECURITY.md](SECURITY.md).

## Status

Early development, maintained by one person.

## License

[MIT](LICENSE).
