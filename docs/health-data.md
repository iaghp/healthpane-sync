# What HealthPane reads and syncs

HealthPane reads Apple Health data on your iPhone, encrypts it there, and sends it to your Mac. Nothing in between can read it: the relay and the network only ever see sealed envelopes (see [envelope-format.md](envelope-format.md) and [security.md](security.md)). This page lists exactly which Health data that covers.

## Data classes

| Data | Status | How it travels |
| --- | --- | --- |
| Quantity types: steps, distances, energy, heart rate, HRV, blood oxygen, respiratory rate, temperatures, weight and other body measurements, blood pressure, blood glucose, nutrition, hearing levels, mobility, running and cycling metrics… (120 types) | **Synced** | One sample per reading, `value` in the type's unit. |
| Category types: sleep stages, stand hours, mindful sessions, symptoms, cycle tracking, heart and hearing notifications, handwashing… (71 types) | **Synced** | One sample per entry, `value` is HealthKit's category value. |
| Workouts | **Synced** | Duration, activity type, active energy, distance, indoor or outdoor, climb, weather, average and highest heart rate, swim location, pool length and strokes, and events (pauses, laps, segments). |
| Workout routes | **Synced** | Every location of the route (time, position to about a meter, altitude, accuracy, speed), linked to its workout. Location data: see [security.md](security.md). |
| Medication doses (iOS 26 and later) | **Synced** | One sample per logged dose: which medication, status, quantity, unit, scheduled time. |
| Medication list (iOS 26 and later) | **Synced** | One record per medication: name, nickname, form, archived, scheduled. |
| NikeFuel | Not read | Nike's retired FuelBand score. Nothing records it now, and whether apps may still ask to read it is undocumented. |
| Audio exposure event (the pre-iOS 14 type) | Not read | Deprecated; the environmental noise notifications that replaced it are synced. |
| State of mind (iOS 18) | Not yet | Needs its labels and associations synced as well as its valence, not done yet. |
| GAD-7 and PHQ-9 assessments (iOS 18) | Not yet | Not done yet. |
| ECG recordings | Not yet | A summary (classification and average heart rate) would fit; not done yet. The voltage waveform is out of scope. |
| Characteristics: date of birth, sex, blood type, skin type, wheelchair use | Not yet | These are profile facts, not samples over time, and need a profile record rather than samples. |
| Clinical records (Health Records) | Out of scope | Reading them requires Apple to approve the health-records entitlement. |
| ECG waveforms, heartbeat series | Out of scope | Raw signal data, large and not charted. |
| Audiograms, vision prescriptions | Out of scope | Not charted yet; vision prescriptions also need per-item authorization. |
| Activity summaries (the rings) | Out of scope | Derived by Apple from the energy, exercise and stand data, which is synced. |

The exact list of types, with each one's unit, how it adds up and the iOS version that added it, is [`HealthCatalogue.swift`](../HealthPaneKit/Sources/HealthPaneSync/HealthCatalogue.swift). Types newer than the iPhone's iOS are skipped there and picked up after an update.

## How authorization works

iOS asks you, never HealthPane, and never tells an app what was refused: a type you turned off simply reads as empty.

- **One sheet for everything else.** On first launch the iPhone app asks to read every quantity and category type in the catalogue that the phone's iOS has, plus workouts and workout routes, in one sheet. iOS lists each type with its own switch. After an update adds types, iOS asks about only the new ones the next time the app opens: the update that added routes asks about routes alone.
- **Medications are chosen one by one.** iOS 26 shares medications per item: you pick which medications HealthPane may read, and each one's logged doses come with it. HealthPane asks only when you choose to. Medications added later are offered to HealthPane from the Health app.
- **What is never asked for.** HealthPane only asks to read. It never writes to Health. Asking to read a type an app may not ask for (a deprecated type, a correlation type such as "blood pressure", clinical records without the entitlement, medication doses in the normal sheet) makes iOS end the app. So only catalogue types go in the sheet, and anything that needs per-item authorization is filtered out of it.
- **A refused type doesn't stop the rest.** If HealthKit answers a read with "not asked yet" or "denied" for one type (medications for someone who never shared any, for example), that type counts as unchanged and the sync goes on to the next. A locked phone still stops the sync, since nothing can be read then. This is checked by reading the code only: it needs an iPhone to test.

## When new types appear

Apple adds Health types with new versions of iOS. To pick them up:

1. Install the new Xcode.
2. Run `swift Scripts/generate-health-catalogue.swift > HealthPaneKit/Sources/HealthPaneSync/HealthCatalogue.swift` from the repository root. The script reads `HKTypeIdentifiers.h` from the iOS SDK and stops, naming them, if a type has no line in [`Scripts/health-catalogue-overrides.txt`](../Scripts/health-catalogue-overrides.txt).
3. Add a line for each new type there: its category, the title the Health app uses (HealthKit's own `Localizable-*.loctable` files on a Mac have them), and for category types how it adds up. Run the script again.
4. Run `swift test` in `HealthPaneKit`. One test checks that the checked-in catalogue matches the generator's output, so a forgotten step fails there. The catalogue records the SDK version it came from (`// iOS SDK:`), and the test runs only with that SDK installed, so it doesn't fail for someone on another Xcode.

Types that are neither quantity nor category types (workouts, workout routes, medications) have a line with `kind=` in the overrides too, so they go through the generator like the rest.

A new type's wire name is its HealthKit identifier without the prefix, in lower camel case (`HKQuantityTypeIdentifierBodyTemperature` → `bodyTemperature`). A shipped wire name never changes. A Mac that doesn't know a type yet keeps the batch and applies the rest once it is updated (see [sync-format.md](sync-format.md)).
