# The Mac's Health database

Once the Mac opens a batch, it lands in `HealthDatabase`: one SQLite file holding every synced sample, plus the queries the dashboards use. It lives in the `HealthPaneStore` library of [`HealthPaneKit`](../HealthPaneKit) and has no UI code, so it builds and tests on Linux too.

```swift
let database = try HealthDatabase(file: appSupport.appending(path: "health.sqlite"))
let inbox = try Inbox(transport: folder, keyring: keyring, store: database, directory: inboxFolder)

let latest = try await database.latest(.heartRate)
let steps = try await database.rollups(of: .stepCount, by: .day, in: lastThirtyDays)
let sleep = try await database.sleep(by: .week, in: lastSixMonths)
```

Each Mac app keeps its own file, by default in its sandbox container: `~/Library/Containers/<bundle ID>/Data/Library/Application Support/HealthPane/health.sqlite` for HealthPane for Mac, and the same with `HealthPane Receiver` as the last folder for HealthPane Receiver. Settings › Storage shows where it is and can move it: you pick a folder, and the data folder (`HealthPane` or `HealthPane Receiver`) goes inside it, with everything in it, the next time the app opens, while the window says it is moving the data (`DataLocation`, `MacModel.settleLocation`). Folders that could leave the Mac (iCloud Drive, the cloud folders macOS knows about, Desktop and Documents, network disks) are refused, since this file isn't encrypted. If the chosen folder can't be found at launch, the app opens nothing until it is back or you point the app at it again. Another tool should open it read-only: the app writes to it as batches arrive.

`HealthDatabase` is an actor, so the app can query it from the main actor with `await` while the inbox writes to it.

## Receiving

`HealthDatabase` is the `BatchStore` the inbox applies batches to, and it follows the [receiving rules](sync-format.md#receiving-rules): each sample ID remembers the batch that last touched it, deletions included, and anything older is ignored. Versions compare by the batch's `createdAt`, then its stream ID, then its sequence, the same total order as `Replica`, so every delivery order ends in the same data. A test applies shuffled and repeated batches to both the database and `Replica` and checks they agree.

- A batch applies completely or not at all.
- A batch's Verify parts apply in the same transaction ([verify.md](verify.md)). Each summary is compared with the same summary computed from the stored samples, a range scan along the samples index, and the result goes in `verifications`. A summary only replaces the result of an older one. A manifest removes nothing: it is kept in `manifests`, and tells which stored samples Health doesn't have (the newest manifest covering a sample leaves it out and is newer than the sample's newest upsert). The results it touches are worked out again, since its summary may have arrived first.
- `commit()` makes applied batches durable. The inbox commits after each page, before it saves its cursor, so a crash can only lose batches the inbox will pull again.

## Queries

| Call | Returns |
| --- | --- |
| `latest(metric)` | The sample that started last. |
| `count(metric)` | How many samples are stored. |
| `samples(metric, in:)` | Samples starting in a range, oldest first, for detail charts. |
| `sample(id:)` | The stored sample with that ID, of any metric, through `versions`; for opening one workout. |
| `route(of: workout)` | The workout's route: the locations of every `workoutRoute` part that starts within ten minutes of it and names it (or names no workout and starts within it), in time order. Empty without one. |
| `bounds(of:)` | The earliest sample start and latest sample end of one metric, or of all of them; `nil` without data. For stopping a chart's back and forward buttons at the edges of the data. |
| `today(metric)` | Today so far, from local midnight (for sleep, last night), as a `Rollup`. |
| `rollups(of:by:in:source:)` | One `Rollup` per hour, day, week, month or year, empty periods included, from every source combined or one alone (see [One source alone](#one-source-alone)). |
| `sleep(by:in:source:)` | One `SleepRollup` per period, with the time in each sleep stage, from every source combined or one alone. |
| `sleepSegments(wakingOn:source:)` | One night as `SleepSegment`s, stretches of a single stage in time order, for a hypnogram. |
| `sources(of: metric)` | Every device and app that recorded the metric (for sleep, not only time in bed), with a name and the dates it recorded, for the source picker on a metric's page. |
| `metricsWithData()` | Every metric with at least one sample, in catalogue order, so a dashboard shows only what exists. One query that hops along the index from one metric to the next, so it costs a lookup per metric rather than a read of every sample. |
| `medications()` | The medication list, archived medications included, by name. |
| `summary(of:in:)` | Verify's summary of one metric over a period, computed as the iPhone computes its own. |
| `verification()` | What Verify found: kinds checked and verified, the months covered, when last checked, and the months that differ. |
| `verifyReport(macID:)` | The report for the iPhone: the months still to repair, newest 200, and how many months it won't ask to repair, counted over all of them. |
| `extras(of:in:)` | A "Mac has more" month's samples Health doesn't have, with the check they answer, for user confirmation; `nil` for any other month. |
| `removeExtras(_:)` | After confirmation: moves exactly the confirmed samples to the archive and returns how many, or none when the month's result changed since. |
| `restoreRemoved(of:in:)` | Puts them back exactly, with the version they had. |
| `deleteRemoved(of:in:)`, `purgeRemoved(at:)` | Empties the archive of one month, or of everything removed more than 30 days ago (also done when the file opens). |
| `removals()` | What can still be put back, by kind and month; also in `verification()`. |

Periods follow the calendar passed in (by default the user's), so a day runs from local midnight to midnight and a week starts on the user's first weekday. Hours are counted from each local midnight rather than read off the clock, so a day with a clock change has 23 or 25 of them (on Lord Howe Island, where the clocks move by half an hour, the last is 30 minutes long). That way a day's hourly bars always add up to its total.

`bounds` across everything leaves out the medication list, whose times are when the iPhone read it rather than Health data. It takes its end from the sample that started last, which the index finds at once. The true latest end means reading every row, about 40 ms for 630,000 samples on a Mac, and only differs when an earlier, longer sample outlasts the last one, such as a night's time in bed.

What a rollup's `value` holds depends on the metric's `aggregation`, which the catalogue gives every metric:

- **Totals** (`sum`: steps, distances, energy, exercise and stand minutes, nutrients…; `workout`: workout minutes): the total. Each sample counts whole in the hour it starts in. Hours are counted from local midnight, an hourly bar is one of those hours, and a week, month or year is the sum of its days, so a total never changes with the chart's granularity. How sources combine depends on whether they measure or log (`sourcesOverlap`, which follows the metric's category):
  - *Activity is measured.* An iPhone and an Apple Watch often count the same walk, so within each hour only the source with the highest total is used. This keeps the Watch's count while it is worn and the iPhone's while it isn't. It applies to steps, distances, energy, flights, exercise, move and stand minutes, workouts and stand hours. This is HealthPane's own approximation, not Apple Health's source priority, so totals can differ slightly from the Health app; for example, it can undercount an hour in which you switched devices.
  - *Everything else is logged.* Food, water, caffeine, alcohol, insulin and inhaler use, mindful sessions, symptoms, cycle tracking, doses and notifications are separate entries, so every source's entries add up: 250 mL of water logged in one app at 09:05 and 300 mL in another at 09:40 is 550 mL. The same entry logged in two apps counts twice. The few measured types outside activity (time in daylight, falls, handwashing) come from the Watch alone.
- **Durations** (`duration`: mindful sessions): the minutes the samples last, from their start and end, added up like totals. One source's overlapping samples add up too.
- **Occurrences** (`occurrences`: stand hours, symptoms, notifications, cycle tracking entries, handwashing, medication doses…): how many samples, added up like totals (long states such as a pregnancy or a contraceptive count once, in the hour they start, rather than as months of minutes on one day). For both durations and occurrences, a sample whose category value records that it didn't happen is left out: a symptom logged as "not present", an hour not stood ("idle"), "no change" in appetite, "none" for bleeding or menopause stage. So stand hours count the hours stood.
- **Readings** (`average`: heart rates, HRV, respiratory rate, blood oxygen, VO2 max, weight, temperature, blood pressure…): the average, with `minimum` and `maximum` for range bars.
- **Sleep** (`sleep`): the average time asleep per night, in seconds, with the shortest and longest night. A night belongs to the day you wake up: sleep that starts between 6 pm the evening before and 6 pm counts for that day. Which devices and apps count is a `SourceChoice`. By default every source counts, combined the way Apple Health does: sources are ranked as Health ranks them by default (entered in Health by hand, then Apple's own devices, then apps and other devices; within that, a source that recorded sleep stages first, then the most time asleep that night, then the most time in bed, and an exact tie goes to the source whose name sorts last, so every query agrees), and each moment counts for the highest-ranked source that recorded a stage then, so lower ones only fill its gaps. `.only(bundleID)` counts one source alone, and a night it didn't record isn't a night. Time in bed is the union of the in-bed samples counted; every other moment counts for one stage, with awake first, then deep, REM, core, and plain "asleep" last. `SleepRollup.nightsInBed` counts the nights with time in bed, for averaging it: the Watch doesn't record it. `sources(of: .sleepAnalysis)` lists every source that recorded sleep, with a name guessed from its bundle ID; one that only recorded time in bed is left out, though its time in bed counts when combined. `sleepSegments` returns those same moments as segments, with neighboring stretches of one stage joined and time in bed left out, so a night's segments add up to its `SleepRollup` durations. Sleep by the hour is always empty, since a night belongs to a whole day.

### One source alone

Someone with an Apple Watch and a ring, a strap, a scale or a second app has several sources writing the same metric. `rollups` takes a `SourceChoice`, the same one sleep takes:

- **`.combined`**, the default, is everything described above and nothing else: activity totals count overlapping sources once, other totals add every source's entries up, readings average every source's readings, sleep is combined as Health combines it. The Summary and category cards always use it.
- **`.only(bundleID)`** counts the samples of one source and ignores the rest. A total is that source's own total, with no hour given to another source; an average, lowest and highest are of its readings alone; `count` is its samples. A source with nothing stored gives empty rollups, never everyone's. Samples that carry no source count when combined and can't be picked alone: an empty identifier gives nothing, for sleep as for everything else.

`sources(of:)` lists what there is to pick for a metric, in Health's default order (entered by hand, Apple's own devices, then apps and other devices), then by name, each with the dates it recorded that metric. The Mac doesn't receive the names Health shows yet, so they are guessed from the bundle ID: an app is the last meaningful part of its ID (`com.ouraring.oura` is "Oura"), and Apple's devices, which all look alike (`com.apple.health.` and an ID), are "Apple Watch" when they recorded something only a Watch measures, heart rate variability or sleep stages (core, deep, REM), and "Apple device" otherwise, which is usually an iPhone. The same rule names a source on every metric's list, sleep included. Stand hours don't tell the two apart, since iPhones can record them too. Nor does plain "asleep", which a sleep schedule on an iPhone can record. Same-named sources are numbered from the one used most recently. A source that alone would show nothing is left off the list: for sleep, one that only recorded time in bed; for metrics whose samples can say something didn't happen (an hour not stood, a symptom not present), one that only ever said that. The list reads every sample of the metric, since nothing indexes samples by source: about 0.3 s per million samples on a Mac (a million heart rate samples, release build). The Mac app lists once per change to the data rather than at every range (`SourceList`), and the metric page shows the chart first when nothing is picked. A stored choice counts only while its source is one of several on the list: with one source left there is no picker, so the page is combined. Rollups of one source cost the same as combined ones.

**Why one source matters most for readings.** A total from two devices is the same quantity counted twice, which combining can settle. Readings from two devices can be different measurements filed under one Health type, and nothing in the sample says which. Heart rate variability is the clearest case: Health's type is SDNN, which is what an Apple Watch writes, from short recordings through the day and night. Oura, WHOOP and Polar report RMSSD, measured during sleep; SDNN and RMSSD are different statistics of the same beats, and SDNN also changes with the length of the recording, so their numbers aren't on one scale. By their own documentation Oura and WHOOP don't export HRV to Health at all, but any app that does write it has only the SDNN type to write to. HealthPane converts nothing and doesn't guess which measure a source wrote, so a combined HRV average across brands can be an average of two different things; the same goes, less sharply, for body temperature, blood oxygen or body fat from different sensors. Picking one source is the way to read such a metric, which is why the picker is on every metric's page.

## Storage

Nine tables (schema 8):

| Table | Holds | Key |
| --- | --- | --- |
| `samples` | One row per stored sample: metric, start, ID, end, value, source, details. | Metric, start, ID, so a range query reads neighboring rows of one index. |
| `versions` | For every sample ID ever received, the batch that last touched it and, while the sample is stored, its metric and start, which find its row. A deleted sample keeps its version with no metric or start: a tombstone. | ID |
| `batches` | Each batch version once: `createdAt` in whole milliseconds, stream ID, sequence. | A number, which `versions` refers to. |
| `names` | Each metric and source name once, such as `heartRate` or `com.apple.health.11111111-…`. | A number, which `samples` and `versions` refer to. |
| `verifications` | Verify's result per metric and UTC month: the summary's batch version, when compared, both counts, whether they matched, how many checks in a row didn't (`misses`; repaired at most twice), the iPhone's two hashes (so the result can be worked out again without a new check), and `extras`, the samples the Mac holds that Health doesn't when they are the only difference ("Mac has more"). | Metric name, start and end in milliseconds. |
| `manifests`, `manifest_ids` | Every repair manifest applied: its metric, its range in milliseconds and the IDs it listed. | The manifest's batch number (and the ID). |
| `checks` | The batches whose summaries were compared, which the report lists back to the iPhone. | The batch number. |
| `removed_samples` | The archive of samples removed on the Mac: each row as stored, the version it had (`batch`), the month it was removed from, when and why (`notInHealth`). Emptied after 30 days. Its sample keeps a tombstone in `versions` at that same version. | ID |

Names and batch versions repeat on millions of rows, so each is stored once and rows refer to it by number; the database keeps `names` in memory, since it holds only a few hundred. Applying a sample looks up its ID in `versions`, compares the stored batch version with the incoming one in SQL (a stream ID compares as its 16 bytes, which sort like its canonical string), and only if the incoming one is newer deletes the old row by its metric and start, writes the new one and records the version.

The file uses WAL with full sync, and its `user_version` records the schema; a file from a newer HealthPane is refused rather than changed. An older file is upgraded step by step when it is opened, in one transaction per step:

- Schema 2 added `samples.workout`, a workout's details as JSON.
- Schema 3 renames it `samples.details`, since doses and medications have details too (as JSON of `MedicationDose` or `Medication`, chosen by the metric's kind), and stores every category value as HealthKit's: stored stand hours flip from 1 stood / 0 idle to HealthKit's 0 stood / 1 idle, and stored mindful sessions' values (their minutes) become 0, since their time is their start and end.
- Schema 4 stores names and batch versions once, as above, and drops the `samples_by_id` index, whose job `versions` now does. Versions in schema 3 kept `createdAt` in seconds; the upgrade rounds it to whole milliseconds, the precision the receiving rules compare. SQLite can't change a column's type, so the upgrade copies both tables in key order, drops the old ones, then compacts the file (`VACUUM`). It needs free disk space of about twice the file while it runs.
- Schema 5 adds `verifications`. Nothing stored before changes; the upgrade only creates the table.
- Schema 6 adds `manifests`, `manifest_ids` and `checks`, and only creates them. Manifests applied under schema 5 aren't kept, but what they removed stays removed: each removal was recorded with the manifest's version, which an older upsert can't beat. Only a sample such a manifest left out that hadn't reached the Mac yet could still arrive late.
- Schema 7 changes no table: it removes, once, any sample whose source is a demo's (it ends in `.HealthPane.demo`), leaving tombstones. The inbox also refuses demo-sourced samples so synthetic data cannot enter a real dataset.
- Schema 8 adds the iPhone's hashes and `extras` to `verifications` and creates `removed_samples`. Nothing stored changes; results from before have no hashes and are worked out again at their next check. Repairs no longer remove anything ([verify.md](verify.md)). Samples an earlier manifest removed aren't in the archive: they were deleted then. The iPhone sending one again, as a repair does once Health has it, still brings it back, since its tombstone is older than the resend.

Batch format 3 (workout details and routes) needed no new schema: a workout's details are still JSON of `Workout`, whose new keys are optional, so workouts stored before decode as they were until the iPhone sends them again (it rereads its workouts once after updating; see [sync-format.md](sync-format.md#reading-a-metric-again-after-an-update)). A route part keeps its compact encoding, the same JSON as on the wire, in `samples.details`, keyed like any sample, so `route(of:)` reads the parts near the workout's start through the samples index.

Rollups are computed when asked, not stored, so they always match the samples and follow time zone changes. On three years of five-minute heart rate and step data (about 630,000 samples) in a Linux container, a year of daily rollups takes 20 to 80 ms and a day of heart rate samples under 1 ms. If a dashboard ever needs more, a daily summary table can be added without changing the API.

## Building on Linux

Apple platforms include SQLite. On Linux, install the headers first: `apt install libsqlite3-dev`.
