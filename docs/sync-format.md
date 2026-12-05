# How HealthPane syncs

The iPhone app reads Health data and sends it to the Mac as **change batches**.
A Mac can't read Apple Health itself, so everything flows one way: iPhone → transport → Mac.

```
iPhone                                   Mac
HealthKit ─▶ SyncEngine ─▶ seal ─▶ Outbox ─▶ Transport ─▶ Inbox ─▶ open ─▶ receiving rules ─▶ local database
           (anchored queries)        (files)  (sees only     (pull after
                                               envelopes)     a cursor)
```

The code lives in [`HealthPaneKit`](../HealthPaneKit), in the `HealthPaneSync` library. Every batch travels inside a sealed envelope, encrypted and signed on the iPhone and opened only on a paired Mac; see [envelope-format.md](envelope-format.md).

## The rules

1. **Only changes are sent, and the first sync sends everything.** Each metric keeps a HealthKit anchor, so a sync reads only what was added or deleted since the last one. The anchored queries have no date predicate, so the first sync (with no anchor yet) reads the whole Health history, however old.
2. **Nothing is lost if the app is killed.** A batch gets its sequence number (saved first), is sealed and goes into an on-disk outbox, and only then does the anchor move forward. An envelope leaves the outbox only after the transport accepts it, and a retry resends the same bytes.
3. **Every batch has a version that all receivers order the same way.** Each install writes one *stream* of batches numbered 1, 2, 3… The numbers survive restarts and are never reused; a crash can leave a gap. Within a stream, `createdAt` never goes backwards: if the clock moves back, the phone repeats the last batch's time. See [Version order](#version-order).
4. **Receivers don't depend on delivery order.** Batches can arrive late, twice, or out of order (CloudKit, for one, makes no ordering promise). The receiving rules below give the same result either way.
5. **One sender at a time.** The iPhone sends in sequence order with a single flush at a time, and a failure stops the flush so later batches don't overtake earlier ones. With several devices ([devices.md](devices.md#sending-to-several-devices)) this holds per device: a device that fails is skipped for the rest of the flush, and the others carry on.
6. **Send while reading.** A sync first sends what is already queued, then reads metric by metric, sending each batch as soon as it is queued. A first sync of years of data fills the Mac in as it goes instead of after the whole history has been read, and a read that stops partway (the phone locked) has already sent what it read. Once a send fails in a sync, the rest of that sync only reads into the outbox, since an unreachable Mac takes seconds to time out per try. A last flush at the end tries once more and reports the error.

## The iPhone's sync state

`SyncState` keeps, in the app's Application Support folder:

- `state.json`: `{"version": 2, "streamID", "lastSequence", "lastCreatedAt"}`, the stream and the last number and time handed out. Rewritten when a batch reserves its number, before the batch is sealed (rule 2). A fresh state also writes it with the first anchor, if that comes before any batch (a page with nothing new still moves its anchor), so reopening keeps the stream and the anchor.
- `anchors/<streamID>/<metric>`: each metric's anchor, as HealthKit archived it (about 400 bytes; for the medication list, its fingerprints). Rewritten when that metric's batch is in the outbox, and not when the anchor didn't change.

So each batch writes two small files. Version 1 kept every anchor inside `state.json`, which grew to roughly 40 KB to 110 KB depending on how many Health types were populated, and rewrote the entire file twice per batch: about 100 KB to 230 KB per batch counting file system writes, compared to about 33 KB now.

Anchors are kept by stream, so a new stream (a fresh install, or starting over for a new Mac, which deletes `state.json`) never picks up an older stream's anchors and skips data; starting over deletes `anchors` too, to tidy up. A version 1 file (one with `anchors` inside) is converted on opening: each anchor is written to its own file, then `state.json` without them, and that last write is the commit, so a crash before it converts again to the same result. An older app can't read a version 2 file and says so ("couldn't open its sync files") rather than starting a new stream, and stops syncing; Send everything again and re-pairing the same Mac don't get past it. It leaves the file alone, so installing a build that has version 2 again carries on where it stopped, with nothing lost.

## Change batch format (version 3)

A batch is a JSON object. Dates are milliseconds since 1970 (UTC).

```json
{
  "version": 3,
  "id": "6F1C2D1E-0B7A-4E7B-9C2F-3D7C1B2A9E10",
  "streamID": "A0B1C2D3-E4F5-4A6B-8C7D-9E0F1A2B3C4D",
  "sequence": 42,
  "deviceID": "7A41C0DE-5B6A-4C3D-9E8F-1A2B3C4D5E6F",
  "createdAt": 1793650000123,
  "upserts": [
    {
      "id": "0E9F3B7C-2A55-4C1D-8E3B-5A6F7C8D9E01",
      "metric": "heartRate",
      "start": 1793649940000,
      "end": 1793649940000,
      "value": 62,
      "source": "com.apple.health.8A1B"
    }
  ],
  "deletions": ["5B2C3D4E-1F2A-4B3C-9D8E-7F6A5B4C3D2E"]
}
```

| Field | Meaning |
| --- | --- |
| `version` | Format version. Reject batches newer than you understand. |
| `id` | The batch's UUID. Use it to ignore a batch you already stored. |
| `streamID` | The install that wrote it. A reinstall or reset starts a new stream. |
| `sequence` | Position in the stream. Strictly increasing, may skip numbers, never reused. |
| `deviceID` | ID of the iPhone that sealed it (the envelope's `producerID`). |
| `createdAt` | When the batch was made, in milliseconds since 1970. Never earlier than the previous batch in the same stream. The first part of the batch's version. |
| `upserts` | Samples to insert or replace, matched on `id` (the HealthKit sample UUID). |
| `deletions` | HealthKit sample UUIDs deleted on the phone. Deleting an unknown UUID does nothing. |

### Metrics and values

`metric` is one of the wire names in HealthPane's catalogue: every HealthKit quantity and category type, plus `workout`, `workoutRoute`, `medicationDoseEvent` and `medication`. [health-data.md](health-data.md) lists what is read, and [`HealthCatalogue.swift`](../HealthPaneKit/Sources/HealthPaneSync/HealthCatalogue.swift) has each type's wire name, unit and HealthKit identifier. A wire name is the HealthKit identifier without its prefix, in lower camel case (`HKQuantityTypeIdentifierStepCount` → `stepCount`), and never changes once shipped.

What `value` holds depends on the metric's kind:

| Kind | `value` | Time |
| --- | --- | --- |
| Quantity (`stepCount`, `heartRate`, `bodyTemperature`…) | The reading in the catalogue's unit for that type, a HealthKit unit string such as `count`, `m`, `kcal`, `count/min`, `degC`, `mmHg` or `mg/dL`. Percentages (`%`) are 0 to 100, not fractions. Heart rate and respiratory rate are per minute. A unitless type (the UV index) has the unit `""`. | `start` to `end` of the reading. |
| Category (`sleepAnalysis`, `appleStandHour`, `headache`, `mindfulSession`…) | HealthKit's category value for that type, unchanged (`HKCategoryValues.h`): for sleep, 0 in bed, 1 asleep, 2 awake, 3 core, 4 deep, 5 REM; for stand hours, 0 stood and 1 idle; for symptoms, a severity from 0 unspecified, 1 not present, to 4 severe; 0 for types without values, such as mindful sessions. | `start` to `end`: a time-based type, such as a mindful session, is measured by them. |
| `workout` | Duration in minutes, with details in `workout`. | The workout. |
| `workoutRoute` | How many locations the sample holds, with them in `route`. | Its first and last location. |
| `medicationDoseEvent` | The quantity taken, 0 when none was recorded, with details in `medicationDose`. | When the dose was logged as taken. |
| `medication` | 0. Details in `medication`. | When the iPhone read the list. |

**Version 2.** The detail objects are optional keys that older readers ignore, so they needed no new version. What did is a change of meaning: every category value is now HealthKit's. Version 1 sent `appleStandHour` as 1 for stood and 0 for not, and `mindfulSession` as its minutes. A reader decoding a version 1 batch converts both (stand hours to `1 - value`, mindful sessions to 0), so batches from an iPhone that hasn't updated, or still in transit, keep their meaning. The converted batch is a version 2 batch and says so, so encoding it again can't get it converted twice. A Mac that only reads version 1 holds version 2 batches until it is updated, as for any newer version. The Mac's database rewrites the samples it already stored when it upgrades (see [mac-database.md](mac-database.md)).

**Version 3.** Workouts carry more details and routes arrive as `workoutRoute` samples. Nothing changes meaning, so a version 2 batch decodes as it is. The bump is for older Macs: a version 2 reader would decode a workout without the keys it doesn't know and store it so, and the iPhone, having sent it, would never send it again. Holding version 3 batches until the Mac updates loses nothing. Update the Mac with the iPhone, or before it.

Samples carry at most one of four detail objects. Every other sample leaves the keys out, so older readers see exactly the batch they always did.

```json
"workout": { "activityType": 37, "energy": 340, "distance": 5200, "indoor": false, "elevationAscended": 34,
             "temperature": 12, "humidity": 64, "averageHeartRate": 152, "maximumHeartRate": 171,
             "events": [{ "type": "pause", "start": 1793649940000, "end": 1793649940000 }] }
```

`activityType` is HealthKit's `HKWorkoutActivityType` raw value (37 running, 52 walking, 13 cycling…). Every other key is left out when the workout didn't record it:

| Key | Meaning |
| --- | --- |
| `energy`, `distance` | Active energy in kcal and distance in meters, from the workout's statistics. |
| `indoor` | `HKMetadataKeyIndoorWorkout`. |
| `elevationAscended` | Meters climbed (`HKMetadataKeyElevationAscended`). |
| `temperature`, `humidity` | The weather: °C and relative humidity 0 to 100 (`HKMetadataKeyWeatherTemperature`, `…Humidity`). Earlier iPhone builds sent humidity 100 times too large (6000 for 60%); the Mac reads a value above 100 as one of those. |
| `averageHeartRate`, `maximumHeartRate` | Per minute, from the workout's heart rate statistics. |
| `swimmingLocation`, `lapLength`, `strokeCount` | For swims: `pool`, `openWater` or `unknown`; the pool's length in meters; strokes counted. |
| `events` | `HKWorkoutEvent`s in time order: `type` is `pause`, `resume`, `motionPaused`, `motionResumed`, `pauseOrResumeRequest`, `lap`, `segment`, `marker` or `unknown`; `start` and `end` (the same except for laps and segments); `strokeStyle` for swim laps (`freestyle`, `backstroke`, `breaststroke`, `butterfly`, `mixed`, `kickboard`, `unknown`). |

Heart rate, running dynamics, power, cadence, effort scores and cardio recovery aren't repeated here: they are samples of their own, which the Mac finds by the workout's time.

```json
"route": { "workout": "1E9F3B7C-…", "part": 0, "start": 1793649940000,
           "time": [0, 1, 1, 1], "latitude": [4885341, 2, 1, 3], "longitude": [234880, -1, 2, 2],
           "altitude": [354, 1, null, -2], "accuracy": [5, 0, 1, -1], "speed": [31, 1, -1, 0] }
```

A workout route (`HKWorkoutRoute`) holds about a location a second, so it travels as one array per field rather than an object per location. Each value is scaled to an integer and written as the difference from the previous one: `time` in whole seconds from `start`, `latitude` and `longitude` in 0.00001° (about 1.1 m), `altitude` in decimeters, `accuracy` (horizontal) in whole meters, `speed` in 0.1 m/s. `null` means the device didn't know the value (an altitude or speed it couldn't measure) and leaves the running value where it was. A real run comes to about 13.4 bytes a location before sealing (`WorkoutRoute.swift`). `workout` is the UUID of the workout HealthKit associates the route with, or, when none is, the one it overlaps most; it is left out if no workout overlaps it.

A route is sent as parts of at most 20,000 locations (about 5½ hours at one a second, roughly 270 KB), so a single sample always fits an envelope; the engine can only halve a page down to one sample. Part 0 has the route's HealthKit UUID as its `id`; part *n* has a version 8 UUID built from SHA-256 of `HealthPane route <route UUID> <n>` (`WorkoutRoute.partID`). A deleted route only leaves its UUID behind, so its deletion lists the IDs of all 16 parts a route can have; deleting IDs that were never sent does nothing. A route over 16 parts (about 88 hours) keeps its first 16. The iPhone reads routes four at a time, since each is large.

```json
"medicationDose": { "medication": "9f2c…", "status": "taken", "quantity": 1, "unit": "count", "scheduledDate": 1793649600000 }
```

`medication` is the `conceptIdentifier` of the medication below. `status` is `taken`, `skipped`, `snoozed`, `notInteracted`, `notificationNotSent`, `notLogged` (a status that was undone) or, for a status added by a later iOS, `unknown`. `quantity`, `unit` and `scheduledDate` are left out when there was none.

```json
"medication": { "conceptIdentifier": "9f2c…", "name": "Ibuprofen 200 mg Oral Tablet", "nickname": "Ibuprofen",
                "form": "tablet", "isArchived": false, "hasSchedule": true }
```

The medication list isn't made of HealthKit samples, so each medication's sample `id` is made from its concept: a version 8 UUID built from SHA-256 of `HealthPane medication <conceptIdentifier>` (`Medication.sampleID`). Sending it again replaces it. An archived medication is sent again with `isArchived: true`; one that leaves the list, or that you stop sharing, is sent as a deletion of that `id`. HealthKit doesn't expose a medication concept's identifier as text, so `conceptIdentifier` is the SHA-256, in hex, of the identifier's secure-coding archive. That is assumed to be the same on every read, in doses and in the list, but is still to be confirmed on a device.

### Reading a metric again after an update

Anchors only move forward, so when an update sends more about each sample of a metric, samples already sent wouldn't get it. Such a metric keeps a revision inside its anchor (`AnchorRevision`): an anchor saved under an older revision, or by a build that didn't keep one, reads as no anchor, so the metric is read whole once and its samples, with the same IDs, replace the ones on the Mac. Workouts are at revision 2, for the details of version 3. Routes are a new metric, so they are read from the start anyway. The sync state itself doesn't change; a new stream starts without anchors and reads everything regardless.

### Sending a period again

The iPhone's Send again sends chosen categories over a period (today, yesterday, the last 7 or 30 days, a year back to the same date, all time, or two dates, both included; `ResendPeriod`) without starting over. It is the same read as a sync with two differences (`SyncEngine.sync(resending:)`): each query carries HealthKit's date predicate without options, so every sample that overlaps the period counts (a night that began the evening before the first day), and it starts from no anchor and pages with anchors kept in memory for that read only. The saved anchors are neither read nor written, so the next sync carries on where the last one stopped. Workout routes and medication doses are read the same way when their category is chosen; the medication list has no dates and goes whole.

Its samples go in ordinary batches of the same stream, numbered and sealed like any other, so the Mac applies them by the receiving rules: a sample it has is replaced by the same one, not doubled. A resend only adds or updates. It sends no deletions: a sample deleted in Health still reaches the Mac as a deletion through the next sync, and a resend can't tell the Mac to drop what Health no longer has. Nothing in the format changed for it.

Verify's repair doesn't remove them either: after resending a period, the iPhone sends a manifest of everything in it (below), and the Mac lists what it holds that the manifest doesn't, for you to remove or keep.

On the iPhone a resend changes none of the sync history (when the last sync was, its batches, how far back the history goes, the samples counted, why the last sync stopped); it records only its own outcome, beside it. `SyncRecord` holds those rules.

### What is sent: a date and sources

You can limit what the iPhone sends, in Settings › Data (`ReadFilter`, kept in the app's settings):

- **Data back to** a date: samples that start before it aren't sent.
- **Sources**: the devices and apps that wrote the data to Apple Health, by bundle identifier (`HealthSample.source`). One turned off isn't sent from that moment on, by sample start. With "Send new sources automatically" off, a source not seen before waits to be turned on.

It is a filter on everything the iPhone reads (`FilteredSource` wraps the Health source), applied before sealing, so it holds for syncs, resends and Verify alike. What a device already has stays there. The medication list has no date or source of its own and is always sent.

- **Loosening sends the stretch at once.** An earlier date, or a source turned back on, lets data through that the sync's anchors have already passed, so the app sends that period again (the resend below). The stretch is saved with the filter as owed (`ReadFilter.owed`) and settled only when every kind of it has been read and queued, so an app stopped partway reads it again when it next comes to the front.
- **Tightening applies from the next read.** Batches read before the change and still waiting in the outbox (a device was out of reach) go as they were sealed. Settings says so.
- **Verify stays consistent.** A source is off by sample start, so a month's summary leaves out exactly what was never sent. Months that start before the date aren't checked at all (`earliestReadable` is no earlier than it): a device may hold older data from before the date was set, which is not a difference.
- **It is one filter for every device.** The devices share one sealed stream, so a source can't be on for one device and off for another.

### Verify: summaries and listings

A batch may carry two more keys, left out when it doesn't (see [verify.md](verify.md)). Batches with them usually have empty `upserts` and `deletions`.

```json
"summaries": [{ "metric": "heartRate", "start": 1793491200000, "end": 1796083200000, "count": 20114,
                "checksum": "9a3f0c21d4e87b10", "fingerprint": "03c4e1aa7f9b2d58" }],
"listing": { "metric": "heartRate", "start": 1793491200000, "end": 1796083200000, "ids": ["0E9F3B7C-…", "…"] }
```

- **`summaries`**: for each metric and UTC month, the samples whose start (in whole milliseconds) is in `[start, end)`.
  - `count`: how many there are.
  - `checksum`: the wrapping sum of the first 8 bytes, big-endian, of SHA-256 over each sample's 16 ID bytes, its start, end and value as big-endian 64-bit integers (milliseconds, and the value in millionths, rounded), then 0 for no source or 1 and the source's UTF-8.
  - `fingerprint`: the same kind of sum over SHA-256 of the 16 ID bytes alone.
  - Both hashes are 16 hex digits.
  - The Mac compares each summary with its own and records the result.
- **`listing`**: a repair's manifest, every sample ID of `metric` whose start is in `[start, end)`. Information, never an instruction: the Mac keeps it and removes nothing because of it. A sample the Mac holds in that range is one Health doesn't have when the newest manifest covering it leaves it out and is newer than the sample's own newest upsert. The Mac shows those, and only you can remove them ([verify.md](verify.md)).
  - Each manifest is complete for its own range, so a period too big for one envelope is sent as several ranges, split only between different start times.
  - An empty `ids` means the range holds nothing.
  - **Sent under `listing`, never `manifest`.** The key is named `listing` to distinguish informational manifests from legacy `manifest` payloads that older receivers treated as automatic deletions; for backwards compatibility, an incoming `manifest` key is decoded as an informational `listing` and removes nothing.

They needed no new `version`: a reader that doesn't know them ignores them and loses nothing, since it only doesn't compare. A bump would have made every batch from an updated iPhone unreadable to an older Mac until it updated.

New metrics may be added without bumping `version`. A reader skips samples with a metric it doesn't recognize but still applies the rest of the batch, and should keep the original batch so those samples can be applied after an upgrade. Read `version` before anything else: a newer version may change the rest of the layout.

### The roster (batch version 4)

When the iPhone adds or removes a device, it queues a batch with one more key, `roster`: the signed list of every receiver, with each one's public keys and every dataset key version sealed to it ([devices.md](devices.md#the-device-list-the-iphone-sends-the-roster) has the layout). Its `upserts` and `deletions` are empty.

Only a batch that carries a roster is version 4; every other batch stays version 3. Unlike Verify's keys, a roster can't be ignored safely: it may carry the key later batches are sealed with. A Mac that only reads version 3 holds it until it updates, as for any newer version, and keeps applying the ordinary batches around it.

A roster is applied only if its `revision` is higher than the one the receiver holds, so the same roster applied again, or an old one replayed, changes nothing. It changes no sample and no version.

### Seed pages

A device added beside others copies the history from another receiver in seed pages, sent over the direct link ([direct-link.md](direct-link.md#seeding-between-receivers), [devices.md](devices.md#seeding-a-new-device)). A page is JSON, sealed in an envelope by the device sending it (`SeedPage`):

```json
{ "seed": 1, "after": "0E9F…", "next": "5B2C…", "total": 2500000, "answers": "p1Zc…",
  "batches": [ { "version": 3, "id": "…", "streamID": "A0B1…", "sequence": 42, "deviceID": "seed",
                 "createdAt": 1793650000123,
                 "upserts": [ { "id": "…", "metric": "heartRate", "start": 1793649940000, "end": 1793649940000, "value": 62,
                                "source": "com.apple.health.8A1B" } ],
                 "deletions": ["…"] } ] }
```

- `batches` holds every sample and tombstone of the page grouped by the version of the batch that last wrote it: each group is a batch with that version's `createdAt`, `streamID` and `sequence`, in the batch format above, with `deviceID` "seed" and a new `id`. A sample keeps any detail object. A tombstone (a sample deleted in Health, or removed on the Mac) is a deletion.
- `after` and `next` are sample IDs: the page holds what comes after `after` in the sending device's order, and `next` is its last, where the next page starts. `after` is left out on the first page and `next` on the last. `total` is how many samples and tombstones the sender held, for progress only.
- `answers` is the SHA-256 of the request the page was made for, in base64. The device that asked takes no other page ([direct-link.md](direct-link.md#seeding-between-receivers)).
- `seed` is the page format. A receiver that doesn't know it holds off.
- The receiver applies each batch by the receiving rules below, as it applies the iPhone's, so a sample or tombstone changes what it holds only if its version is newer. One difference: a seed's deletion also wins against a sample of the same version. A sample removed on the other device keeps the version of the batch that stored it, so the new device may meet that very batch on the relay; with this rule the sample ends removed whether the batch or the seed comes first. A seed and the stream can arrive in any order and in any overlap, and end in the same data.

## Receiving on the Mac

`Inbox.swift` pulls envelopes after its saved cursor, opens each one, and checks that the batch's `streamID`, `sequence` and `id` match the envelope header. The cursor moves forward only after a page is applied and committed. Then the inbox tells the transport it may discard that page: the Mac's envelope folder deletes those envelopes, since the database has their data (keeping them all took as much disk again as the database). The folder ignores an exact resend while the first copy is still there; after that a resend is stored and applied again, which the receiving rules make harmless. A database that is lost can't be rebuilt from the folder any more: the iPhone has to send everything again.

The inbox drops samples whose source ends in `.HealthPane.demo`, a demo's made-up data, so demo samples never enter a real dataset.

Transports hand the inbox each envelope's bytes as stored, unparsed, so an envelope in a format this version can't read still reaches the inbox instead of failing the whole page. An envelope that can't be fully applied never blocks the ones after it:

- **Held** and retried on every receive, if it may open later without changing: it came from a newer app version (a newer envelope or batch format), or from a device or key version this Mac doesn't know yet.
- **Waiting for an update**, if it opened but some samples are of a metric this version doesn't know. The known samples are applied now. The envelope is kept and applied again on the first receive after each launch, so a newer HealthPane applies the rest. Applying the known samples again changes nothing.
- **Rejected** if it never will: it was tampered with, is damaged, or belongs to another dataset. It is reported and kept in a quarantine folder so the app can show it.

Kept envelopes are named by the SHA-256 of their bytes, so two different copies of one batch never overwrite each other.

## Receiving rules

`Replica.swift` is the reference implementation. The Mac's database follows the same rules; see [mac-database.md](mac-database.md).

- For every sample UUID, remember the version of the batch that last touched it, **including deletions** (keep a tombstone).
- Apply an upsert or deletion only if its batch is newer than that version; otherwise ignore it.
- "Newer" follows the version order below.
- Applying the same batch again changes nothing.
- A Verify manifest changes nothing: no sample and no version.
- On the Mac only, you can remove a sample Health doesn't have. That keeps the sample's version as a tombstone, as a deletion would but without moving it, and putting it back keeps it too, so either is invisible to the rules: whatever the iPhone sends that is newer than the sample's last upsert wins, in any order ([verify.md](verify.md#removing-what-health-doesnt-have)).

With these rules, any delivery order and any number of repeats end in the same data.

### Version order

A batch's version is the triple (`createdAt`, `streamID`, `sequence`). Batch X is newer than batch Y when, compared in this order:

1. X's `createdAt` is later (compare whole milliseconds);
2. if equal, X's `streamID` is greater, comparing the canonical uppercase UUID strings (the same as comparing the 16 bytes);
3. if equal, X's `sequence` is higher.

Equal versions are not newer, so a repeat changes nothing.

A receiver takes a `createdAt` more than a day ahead of its own clock as a day ahead (`HealthDatabase.versionLead`). A batch dated years ahead, from a paired device gone wrong, would otherwise beat every later batch and every repair for good. Clocks set by the network differ by seconds, so a real batch keeps its version.

This is a total order computed from the batch alone, so every receiver ends in the same state whatever order batches arrive in. An earlier rule ("sequence within a stream, `createdAt` between streams") wasn't: with a clock that moved back, three batches across two streams gave different results in different orders. Because the phone never lets `createdAt` go backwards within a stream, the order inside one stream is still the sequence order.

Between streams, the later clock wins. A new stream starts after a reinstall or when pairing with a new Mac, and it resends everything currently in Health, so a stale clock on the new stream can only matter for samples the old stream changed at a later time.

## Transports

A transport carries sealed envelopes and never sees Health data. It only has to do two things (see `SyncTransport.swift`):

- `push(envelope)`: store an envelope. Pushing the same bytes again must be harmless.
- `pull(after: cursor)`: return the stored bytes of envelopes after an opaque cursor, oldest first, plus the next cursor. Don't parse them: the inbox does, so it can hold ones it can't read yet.
- Optionally, `discard(through: cursor)`: the inbox has applied and committed everything up to the cursor, so copies kept on this device can go.

### Direct link and self-hosted relay

The active transports are the direct TCP link ([direct-link.md](direct-link.md)) when the iPhone can reach the Mac directly over the local network or a configured address, and an optional self-hosted HTTP relay ([relay.md](relay.md), [self-hosting.md](self-hosting.md)) when the devices aren't online together. The relay ships both as a Swift server in `Relay/` (Docker or native) and as a Cloudflare Worker in `RelayWorker/`, and the documented HTTP API is small enough to implement in any language.

### CloudKit (optional, unused by the apps)

`CloudKitTransport` remains in `HealthPaneSync` as an optional transport implementation, while the apps use the local direct link and optional self-hosted relay instead due to App Store Review Guideline 5.1.3(ii) ("apps may not store personal health information in iCloud"). In `CloudKitTransport`, envelopes are records of type `ChangeBatch` in a custom zone named `HealthPane` in the user's **private** database, with the sealed envelope in `payload` and the batch `id` as the record name. The Mac pulls with zone change tokens, and a record without a readable payload stops the pull with an error instead of being skipped. Storage counts against the user's iCloud quota, and building with CloudKit requires your own container on a paid Apple Developer account.

## Limits Apple imposes

- Health data can only be read while the iPhone is **unlocked**.
- Background syncs are best-effort with no guaranteed schedule. The iPhone app asks HealthKit for background delivery of every type (one `HKObserverQuery` for all of them, started at each launch), so iOS wakes it when new data is saved and it syncs the types that changed. Measurements recorded all day (heart rate, energy, steps…) ask for at most hourly wakes, the rest for immediate ones ([background-sync.md](background-sync.md#how-often-health-wakes-the-app)). iOS decides when that happens: step count, for one, at most once an hour, and never while the phone is locked, because Health data is encrypted then. Opening the app always syncs.
- A sync sends the existing backlog first, so already-captured data still goes out when Health data can't be read. Batches read before the phone locks are sent before the sync stops.
- Envelopes max out at 1 MB (CloudKit records too), so the iPhone reads at most 2,000 changes per batch. A page whose envelope would still be too big is halved, each half its own batch, until every part fits, so no data can stop a metric from syncing.
- A full sync runs one anchored query per observable type the phone supports, up to 195 catalogue types. A type with nothing new costs one HealthKit query and writes nothing. A background wake can read just the types iOS says changed (`SyncEngine.sync(only:)`).
- A type you haven't been asked about, or turned off, counts as unchanged rather than failing the sync.
