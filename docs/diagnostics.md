# Diagnostics

The iPhone and the Mac each keep a small log of what their syncs did, so a developer can see why a sync was slow, stopped or never arrived, and compare the two sides. It holds no Health values and never leaves the device unless you export it. It does show which kinds of data were synced, how many samples and when, so treat an exported file as personal.

The line types and the writer are in [`HealthPaneKit/Sources/HealthPaneSync/Diagnostics.swift`](../HealthPaneKit/Sources/HealthPaneSync/Diagnostics.swift). The apps' hooks are in `PhoneModel.syncOnce` and [`Apps/MacShared/MacDiagnostics.swift`](../Apps/MacShared/MacDiagnostics.swift).

## The file

`diagnostics.jsonl` in the app's own `HealthPane` folder (Application Support; on the Mac, inside the app's sandbox container, and `HealthPane Receiver` for the receiver). JSON Lines: one JSON object per line, keys sorted, times in ISO 8601 UTC (`2026-11-20T10:00:00Z`), every line with `"v": 2`, the format's version, bumped if a field's meaning changes (2: sequence numbers became runs, below; in version 1 they were a lowest and highest number, which hid gaps). Older version 1 lines are left as they are, not converted: turning a lowest and highest into a run would claim the numbers between. They are only bounds, and the comparison below skips them.

It is at most **512 KB**. A line is appended to the file; when one would take it past 512 KB, the file is rewritten once, keeping the newer half. That's a few hundred syncs on the iPhone, more on the Mac. Demo runs (`-demoHealthData`, `-demoMac`) log to a file in the temporary folder instead.

Writing costs one small append per sync on the iPhone and one per burst of receives on the Mac. Launches and wakes on the iPhone wait in memory and go with the next sync's line, so a wake adds no write of its own. A write that fails is dropped: logging never stops a sync.

## What a line records

Every line has `at` (when it was written), `event` and one object named after the event.

| Event | Where | What |
| --- | --- | --- |
| `launch` | both | App version and build, OS version, device model identifier (`iPhone16,1`, `Mac15,6`, never the device's name). iPhone: whether iOS launched it in the background. Mac: the schema the database upgraded from (`upgradedFrom`, absent when it didn't), how long opening took, the database's size. |
| `wake` | iPhone | `via`: `health` (with the `types` that changed, when iOS says), `refresh`, `iCloud` or `relay` (with `sent`, when the Mac asked, when known); the app's state. |
| `sync` | iPhone | One per sync, written as it ends, whichever way. See below. |
| `receive` | Mac | One per burst of receiving. See below. |
| `error` | both | `context` (where, in a word or two: `open`, `receive`, `relay pull`, `sync files`, `health access`, `background delivery`) and `error`, the error's name. |

A **sync** line: `id` (random); `kind` (`sync`, `resend`, `everything`, `verify`, `repair`); `triggers`, everything that asked for it, since requests that arrive while a sync runs join the next one (`syncNow`, `appOpened`, `healthChange`, `refresh`, `iCloudWake`, `relayWake`, `paired`, `healthAccess`, `medications`, `sendAgain`, `sendEverything`, `verify`, `rollingVerify`, `report`, `carryOn`); `only`, the kinds of data asked for (absent: every kind); `start`, `end`, `seconds`; `live` (user-initiated, so it showed progress) and `continuedTask` (iOS 26 agreed to keep it running after leaving the app); `startState` and `endState` (`active`, `inactive`, `background`) and `lockedAtEnd`; `previousCutShort` when the sync before ended without saving its counts (iOS stopped the app mid-sync); `stream`, the batch stream's first eight characters; `queued` and `sent`, the sequence numbers read into batches and sent, as runs (`sent` can include batches an earlier sync left), with `batchesQueued` (counted as batches are queued, so a read that failed partway still says how many), `batchesSent`, `bytesSent`, `viaRelay` (batches that went to the relay because the Mac was out of reach) and `waiting` (left on the iPhone); `kindsRead`, and `samples` and `pages` read per kind of data, only kinds with any; `stoppedReading`, the kind being read when it ended early; `outcome` (`done`, `interrupted`, `failed`, `locked`, `stopped`, `abandoned`; `locked` is a read that failed with the iPhone locked, normal for a background wake) and `error`; `footprintBytes` (the app's physical memory footprint as it ended) and `thermal`. Verify and repair lines ([verify.md](verify.md)) add `checks` (summaries sent), `unsteady` and `unreadable` (kinds left unchecked because Health kept changing, or showed none at all), `manifests`, and for a repair `differences` (months the Mac's report listed) and `repaired` (the months repaired, as `heartRate 2026-10`, UTC).

A **receive** line covers a burst: during a sync the Mac runs a receive pass for about every batch, so a line per pass would fill the log in one whole-history sync. Arrivals and passes add up until nothing has arrived or been applied for 30 seconds, or the app quits, then one line: `start`, `end`, `passes` and `applySeconds`; `wifi` and `wifiBytes` (envelopes that arrived over the local network) and `relay` (collected from the relay); `pulled` and `bytes` (taken from the received folder); `applied`, `held` (kept for later at the end), `rejected` by reason; `upserts` and `deletions` (samples applied); `streams`, the sequence numbers applied per stream, as runs; `checks` and `manifests` (Verify's summaries compared and manifests applied, on every line, 0 when none) and `differences` (months differing at the end, when Verify ran in the burst); `databaseBytes` and `footprintBytes` at the end.

**Sequence numbers** (`queued`, `sent`, and each stream in `streams`) are runs of consecutive numbers, lowest first: `{"runs": [[1, 1], [3, 3]]}` is batches 1 and 3, without 2. Runs that touch are joined (`[[1, 3]]` once 2 arrives). A line keeps at most 32 runs; a number that would start a 33rd is left out and the object gets `"more": true`, so a list with `more` is incomplete. Gaps are normal on both sides when a page was too big to seal and was split: the number reserved for the attempt is skipped.

Errors are logged by name only: an enum's case names (`HealthPaneSync.DirectLink.Failure.unreachable`, `HealthPaneSync.ReceiveError.envelope.badSignature`), or anything else's type with its domain and code (`Foundation.URLError NSURLErrorDomain -1009`). Never an error's message or what it carries, which can hold a path, an address or text from elsewhere.

## What it never records

No Health values, no sample contents or IDs, no Verify checksums or fingerprints (they are made from Health values), no names of medications, no sources (the apps that recorded data), no locations, no dataset or device IDs, keys or tokens, no relay address, no device or user names. Kinds of data appear only by their catalogue names (`heartRate`, `stepCount`), with counts and times: enough to tell which kinds someone records and roughly when, which is why an export is personal. A test (`theLinesOfARealSyncHoldNoHealthData` in `DiagnosticsTests.swift`) runs a sync through sealing and the Mac's inbox with a value, a source and a medication that must not appear, and checks every key of every line against a list; a new field means updating that list, and this page.

See also [security.md](security.md#diagnostics).

## Exporting

- **iPhone:** Settings › Export diagnostics, which asks how much (the last 24 hours, 7 days, 30 days, or everything) and opens the share sheet with `HealthPane-iPhone-diagnostics-<date>.jsonl`. A shorter file shows less of what was recorded when. AirDrop it to the Mac or save it to Files.
- **Mac:** Settings › Storage › Diagnostics › Export…, which asks where to save `HealthPane-Mac-diagnostics-<date>.jsonl`. The Storage tab also shows the log's size.

The date in the name is UTC, like the times inside.

## Comparing the two

Put both files in one folder. Lines are ordered by time on each side; the clocks of the two devices can differ by a second or two.

- **Match by sequence numbers.** Every number in an iPhone `sync` line's `sent` runs should be in the runs of a later Mac `receive` line's `streams` for the same stream prefix (the second example below lists the ones that aren't). A number missing means a batch that left the iPhone and hasn't been applied: look at the Mac's `held` and `rejected`, or at the iPhone's `viaRelay` (still on the relay until the Mac collects them, which it does every minute while data is arriving and backing off up to every 15 minutes when idle).
  If either side has `"more": true`, that line's list is incomplete, so a number can look missing, or a send look covered, when it isn't: check by time instead.
- **Bytes:** the iPhone's `bytesSent` over a period should match the Mac's `wifiBytes` for the batches that went directly; the relay route carries the same envelopes.
- **Why a sync stopped:** `outcome`, `error`, `endState` and `lockedAtEnd` on the iPhone (`outcome: locked`, usually with `HKError` code 6 and `lockedAtEnd: true`, is the phone locking; `cancelled` with `endState: background` is iOS's time running out), and `previousCutShort` on the next line when iOS ended the app mid-sync.
- **Wakes:** a `wake` line followed by a `sync` line whose `triggers` include it shows how long the wake took to sync.

For example, with `jq`:

```sh
jq -c 'select(.event == "sync") | .sync | {start, kind, triggers, outcome, stream, sent, seconds}' HealthPane-iPhone-diagnostics-*.jsonl
jq -c 'select(.event == "receive") | .receive | {start, applied, held, rejected, streams}' HealthPane-Mac-diagnostics-*.jsonl
```

Batches the iPhone sent that no Mac `receive` line applied, by sync (name the two files):

```sh
jq -n --slurpfile phone HealthPane-iPhone-diagnostics-2026-11-20.jsonl --slurpfile mac HealthPane-Mac-diagnostics-2026-11-20.jsonl '
  def numbers: [.[] | range(.[0]; .[1] + 1)];
  ([$mac[] | select(.v >= 2 and .event == "receive") | .receive.streams | to_entries[]]
   | group_by(.key) | map({key: .[0].key, value: ([.[].value.runs[]] | numbers)}) | from_entries) as $applied
  | $phone[] | select(.v >= 2 and .event == "sync" and .sync.sent != null) | .sync
  | {id, start, stream, more: (.sent.more // false), missing: ((.sent.runs | numbers) - ($applied[.stream] // []))}
  | select(.missing != [])'
```
