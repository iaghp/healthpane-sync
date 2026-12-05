# Verify

Verify proves the Mac holds exactly what Apple Health holds, and repairs what differs.

**The safety model, in plain words.** Verify adds to the Mac by itself, and never removes from it. Your iPhone's Health is never changed at all. When the Mac holds samples Health doesn't, it shows them and leaves the decision to you: Health may not have them because they were deleted, or because an iPhone still restoring from iCloud hasn't got them back yet, and then the Mac's copy may be the only one left. Removing them is a step you take on the Mac, after a confirmation, and you can undo it for 30 days.

The transport already guarantees a lot. Envelopes are sealed and signed, sequence numbers and signed receipts catch loss, and samples are keyed by their HealthKit UUID, so repeats are harmless ([sync-format.md](sync-format.md)). None of that catches three problems:

- the iPhone reading Health wrong or missing a change, such as a deletion its anchored query never delivered;
- the Mac storing a value with the wrong meaning, as when humidity was stored 100 times too large;
- an anchor bug that skips data.

Verify compares the two ends directly, one kind of data and one month at a time.

The code is `HealthPaneKit/Sources/HealthPaneSync/Verify.swift` (the summary math, months, manifests, report and the iPhone's ledger), `SyncEngine.verify` and `SyncEngine.repair`, the Mac's side in `HealthDatabase` (Verify section), `Apps/MacShared/MacVerify.swift` and `Apps/iPhone/PhoneVerify.swift`.

## How it works

1. **The iPhone summarizes.** For each kind of data, it first sends what changed since the last sync, so the Mac should now hold what Health holds. It then reads the kind's samples over the period a page at a time and folds each into a total for its month. Last, it checks that nothing of that kind changed meanwhile. The summaries go to the Mac in an ordinary batch, sealed and numbered like any other.
2. **The Mac compares.** As it applies that batch, it computes the same summary from its own database for each month and records the result.
3. **The Mac answers.** It seals a report of the months that differ and signs it with its own key. The iPhone fetches the report over the direct link, or from the relay.
4. **The iPhone repairs.** For each month that differs, it does three things:
   - sends the month again (the Send again read), which adds what the Mac lacks;
   - sends a *manifest*, the full list of that month's sample IDs, so the Mac can tell which of its samples Health doesn't have;
   - sends a fresh summary, so the Mac can confirm the repair.
5. **You decide.** A month where the Mac still holds samples Health doesn't is shown on the Mac as "Mac has more", with Remove from Mac… ([below](#removing-what-health-doesnt-have)).

## A summary

`PeriodSummary` covers one metric over one period `[start, end)`, which travel as absolute times. It holds:

- `count`: the samples whose **start** falls in the period. So a sample is never counted in two months, and a night that starts on the 31st belongs to that month.
- `checksum`: a wrapping 64-bit sum of the first 8 bytes of SHA-256 over each sample's ID, start, end, value and source.
- `fingerprint`: the same kind of sum over SHA-256 of each sample's ID alone. When the counts and fingerprints match but the checksums don't, the samples are the same but their values differ. The Mac shows "Values differ" when the counts are equal.

Both sides compute it with the same code (`PeriodSummary.Tally`), from the value the Mac stores: the wire value, after the iPhone's conversions. A Mac that stores a value with another meaning therefore shows up as a difference.

**Why sums of hashes.** A sum is order-independent, so HealthKit's order and SQLite's don't matter, and it is computed a sample at a time without holding a month in memory. A sorted SHA-256 over all the IDs would need them all at once. XOR would also be order-independent, but adding is just as cheap, and 64 bits leave an accidental match at 2⁻⁶⁴. An adversary isn't a concern here: everything that is compared arrived authenticated.

**Rounding.** Times are rounded to whole milliseconds and values to millionths, as integers, before hashing.

- Times travel as JSON numbers of milliseconds and come back from SQLite as seconds, which can differ in the last bit.
- SQLite stores an integral REAL as an integer, so -0.0 comes back as 0.0.
- A millionth is far finer than any Health unit's resolution, and far coarser than a double's rounding error at those magnitudes.

A source is hashed with a marker byte, so a missing source and an empty one differ. On the wire the two hashes are 16 hex digits, so readers whose JSON numbers are doubles get them exactly.

## What is checked

- **Quantity, category, workout, workout route and medication dose samples:**
  - **Every sample:** its ID, times and `value`.
  - **Workouts:** `value` is the duration.
  - **Route parts:** `value` is the number of locations.
  - **Not checked:** the detail objects, such as a workout's weather or events, a route's locations, a dose's status.
  - Checking those would mean hashing a canonical encoding of every detail type on both sides. A detail that is wrong but whose sample is otherwise right goes unnoticed.
- **Not the medication list.** Its samples' times are when the iPhone read the list, not Health data, and every sync already compares the whole list with fingerprints and sends what changed.
- **Not a kind Health shows no sample of at all.** HealthKit returns nothing for a type whose read access is off, and that must not look like "everything was deleted". When a month has no samples, the iPhone asks for Health's earliest sample of that kind (one query, limit 1). If there is none, the kind is left unchecked and never repaired.
- **Not a month Health doesn't let HealthPane read in full.** Since iOS 27 users can limit an app to recent history, and change that at any time; HealthKit then shows nothing older, while a recent sample still makes the kind look readable. So each kind's months start at the first one that begins at or after `earliestReadable` (the later of `earliestPermittedSampleDate()` and the type's `earliestAuthorizedSampleDate(for:)`). It is asked before the months are read and again after, and a repair asks before and after its read too, since access can change after a check. If HealthKit can't say, nothing of the kind is checked or repaired.

## Periods: UTC months

Verify uses **UTC months** rather than calendar months in the device's local time zone.

- Results are stored by period, and the rolling check keeps a cursor of months.
- A phone that travels, or a clock change, would make months that overlap the ones already checked. Their results couldn't be combined, and the cursor would drift.
- In UTC a period's bounds never change.
- The cost is that a month's edges are off from local midnight by the time zone offset. That matters to nobody checking integrity.

The arithmetic is integer civil-date math (`UTCMonth`), since it runs for every sample read.

"Last 30 days" and "Last year" mean the UTC months that overlap them. "Everything" starts at each kind's first month with data, or earlier at the oldest sample ever sent or that the Mac holds (the report's `holdsSince`), whichever is oldest. Otherwise a month whose samples were all deleted in Health, with a deletion the Mac never got, would go unchecked: Health's history would just seem to start later. The bound is one for every kind, so a kind that started later has some empty months checked too.

## Reading on the iPhone

The read reuses Send again's paged anchored query with a date predicate and a throwaway anchor, then keeps samples by start (`SyncEngine.tally`). The predicate asks for samples that **overlap** the period, widened by a second at each end.

The widening is there because HealthKit may or may not count an instant exactly at a boundary as overlapping. If a manifest left out a real sample at a month's first instant, the Mac would list it as one Health doesn't have. With the margin, an instant at the start is inside the wider interval whichever way HealthKit compares. Samples that start outside the period are dropped before they are counted.

**Consistency.** A summary that includes a sample the Mac hasn't been sent yet would look like a difference and trigger a pointless repair. For the current month that would happen all the time. So for each kind, inside the engine's one-read-at-a-time queue, the iPhone:

1. sends what changed since the last sync (the anchored read);
2. reads the summary;
3. asks HealthKit for changes since the anchor just saved, and requires there to be none. The anchor isn't moved.

When nothing changed, what was read is exactly what the Mac has been sent, the batches before the summary in the stream. A kind that keeps changing is tried three times, then left for next time and logged as `unsteady`.

Verify's first step is a sync of each kind it checks, so it moves anchors and counts as a sync (never as a whole-history one).

## The wire

Batches carry two optional keys, `summaries` and `listing`, which holds a manifest ([sync-format.md](sync-format.md)). The batch format stays at **version 3**.

- An older Mac ignores keys it doesn't know and loses nothing: it simply doesn't compare.
- A bump would make every batch the new iPhone writes unreadable to an older Mac, and stall the whole stream until it updates, as version 3 did. That price was worth paying for version 3, whose workouts an older Mac would have stored without their details. Here nothing is lost by ignoring the keys.
- **Informational key name (`listing`).** Repair manifests travel under `listing` rather than the legacy `manifest` key, which older receivers treated as automatic deletions. Older receivers ignore `listing` as an unknown key, while incoming `manifest` payloads are decoded as informational listings and remove nothing.

## On the Mac

The result for each metric and month is a row in the database's `verifications` table, which was added in **schema 5** ([mac-database.md](mac-database.md)). It is in the database rather than in a file because:

- it is written in the same transaction as the batch that carried the summary, so a crash can't lose a result for an envelope already deleted;
- it moves with the dataset when that is archived.

The comparison is a range scan along the samples index, `(metric, start, id)`, a row at a time.

A result is replaced only by a summary from a **newer** batch, compared in the receiving rules' version order. An envelope delivered again, or held and applied late, can't overwrite a fresher result.

Each row also keeps the iPhone's two hashes, so the result can be worked out again when the Mac's samples change without a new check: a manifest arriving after its summary, or samples being removed or restored. And it counts the **misses**: checks in a row that didn't match. A match resets the count, and so does "Mac has more", which a resend can't change.

- The report lists a month while its misses are at most 2, so a month is repaired at most twice in a row (`HealthDatabase.repairAttempts`).
- After that, Settings › Storage shows it as "Not repaired", and the Mac stops asking. A difference a resend can't fix, such as a bug on the Mac, would otherwise loop.
- A later check that matches resets it.

**One iPhone.** Each iPhone's summaries and manifests cover only its own Health. With two iPhones sharing one dataset, one's would list the other's samples as ones Health doesn't have. So while more than one iPhone is paired, the inbox drops summaries and manifests (`Inbox.handle`), and Verify does nothing.

## Repairs and manifests

A manifest (`PeriodManifest`) lists every sample ID of a metric whose start falls in `[start, end)`. It is information, never an instruction: the Mac keeps it (`manifests` in [mac-database.md](mac-database.md)) and removes nothing because of it.

The checks above establish that a month was readable and didn't change while it was read, but not that Health's history is complete: an iPhone restoring from iCloud can show only part of a month's samples, with full access and nothing changing. Taking one read as the whole truth would delete samples from the Mac that may be the only copy left. Absence alone is no evidence of deletion, so the Mac never deletes samples automatically from a manifest. Deletions reported directly by HealthKit (positive evidence from the anchored query) are still applied as usual.

**What Health doesn't have.** A stored sample of the manifest's metric is an *extra* when the newest manifest covering its start doesn't list it and is newer than the sample's own newest upsert.

- Only the newest manifest counts, so a sample Health has restored since an older one isn't an extra.
- A sample sent after the manifest was made is Health's later word, so it isn't one either, whichever order the batches arrive in.
- **It is complete on its own.** A month of heart rate can hold about 20,000 samples, more than fits one envelope. The iPhone therefore splits the period into ranges of at most 10,000 IDs (about 390 KB of JSON). It splits only between two different start milliseconds, and each manifest speaks for its own range. Manifests are never halved like a page of samples.
- **An empty list means the range is empty.** The guard below keeps that from coming from a kind whose access is off.

When the samples the Mac holds, without its extras, match the iPhone's summary, the month's only difference is the extras: **Mac has more**. It isn't verified, isn't asked to be repaired again (a resend can't change it), and is counted with the months not repaired in the report, so the iPhone never reads it as a match. When other differences remain, the month is repaired as any other.

A repair reads like a check: it sends what changed, reads the period, and requires nothing to have changed meanwhile, three tries in all. A read Health changed during sends no manifest, which could leave out a sample the Mac hasn't been sent yet, and no summary; the period waits for the next report.

**An empty read is the truth only beside older data.** A period where Health shows no sample gets an empty manifest only when Health shows one of the kind from before it. Older than everything Health shows, it is compared, shown as differing, and not repaired: a history still restoring from iCloud, which may show only its later months, would otherwise list years of the Mac's samples as ones Health doesn't have.

## Removing what Health doesn't have

Only you can remove extras, on the Mac, from Settings › Storage › Verified: Remove from Mac… on a "Mac has more" month, then a confirmation naming the count, the kind and the month. Opening it takes the exact samples offered and the check they answer (`HealthDatabase.extras`, whose `revision` is the summary's batch); confirming removes those (`removeExtras`).

- **Removed is like deleted.** The rows move to the `removed_samples` archive (schema 8), with when and why. They are gone from the dashboard, the rollups and Verify's own summaries, and the month now matches. Each keeps its version in `versions` as a tombstone, so an older batch can't bring it back.
- **Undo puts them back exactly** (`restoreRemoved`): the same rows, with the version each had. Removing and restoring are therefore invisible to the receiving rules: whatever the iPhone sends that is newer than a sample's last upsert wins, as it would have without them. A newer upsert (Health has the sample after all) brings a removed sample back, and the archive no longer offers it; a newer deletion removes a restored one, even a deletion Health made before you pressed Undo that was still on its way. Restoring with a version made on the Mac would have been dated by the Mac's clock, and would beat such a deletion; it would also stop the sample being listed as one Health doesn't have.
- **For 30 days.** The archive is emptied of what was removed more than 30 days ago when the file opens and each time the Mac refreshes Verify's results. Delete for Good… empties one month's at once. The tombstones stay.
- **The result decides, not the manifest alone.** A sample is offered only while its month's result is "Mac has more". A newer summary that matches everything the Mac holds is Health's word that it has the samples an older manifest left out, so the month is verified and nothing is offered, though that manifest is still the newest. "Mac has more" itself needs Health's summary to match the Mac's samples without the extras exactly, so an extra it names can't be in Health.
- **What was confirmed, or nothing.** In the removal's own transaction the Mac recomputes the month's result, then removes only if it is still "Mac has more", for the same check, with exactly the samples offered. Otherwise it removes nothing and the list shows what is true now: a newer summary verified the month while the confirmation dialog was open (even with the same count), a newer check replaced the one confirmed, a sync brought a sample back, or a late batch stored another.
- A removal commits at once, so a crash can't undo it.

Tests cover a partly restored month, a newer matching summary canceling an open removal, a removal of other samples than those confirmed, a removal hiding a sample from samples, rollups and summaries, Undo restoring it exactly, a newer upsert bringing a removed sample back, a later deletion removing a restored one (arriving before or after the Undo), the 30-day archive expiry, a removal across a crash, a manifest arriving after its summary, only the newest manifest counting, a split manifest, a manifest under the legacy `manifest` key, upgrades from schemas 4, 5 and 7, and the database matching `Replica`, in which manifests change nothing either.

## The Mac's answer

The report (`VerifyReport`, format 2) holds:

- `checked`: the batches whose summaries the Mac compared, by stream and sequence number, the newest 1,000 (the Mac's `checks` table). The iPhone takes a check as answered only when its own batch is listed. A newest-time watermark, as format 1 had, could pass a check still on the relay when a later one arrived over Wi-Fi first.
- `differences`: the months that differ and that the Mac still wants repaired, with both counts and the time of the summary they answer. The newest 200, queried apart from the months it no longer asks for, so those can't crowd out one still to repair.
- `notRepaired`: how many months differ that the Mac doesn't ask to repair: those that still differ after its last repair attempt, and those where the Mac has more. Counted over all of them, apart, so neither ever reads as a match.
- `holdsSince`: the earliest sample the Mac holds, so a check of everything also covers months only the Mac still has (below).
- `received`: every batch the Mac has applied in its four newest streams, as runs of sequence numbers (`[[1, 4], [7, 7]]` is 1 to 4 and 7). This is how the iPhone knows that what it left on a relay reached the Mac ([relay.md](relay.md#what-the-iphone-believes)). Every batch, not just the highest number: a later batch that came over Wi-Fi says nothing about an earlier one still on the relay.
- `missedHistory`: the Mac's latest request for the whole history, made when a relay no longer had history it hadn't collected. Left out when it never has.
- `unrepaired`: the UTC years with a month counted in `notRepaired`. The count alone doesn't say where those months are, so with a Mac from before this the iPhone shows no year as matching while the count isn't zero.
- `sources`: how many samples the Mac holds from each source (the bundle identifier of the device or app that wrote them to Health). The iPhone lists the sources from it in Settings › Data › Sources. Left out by a Mac from before it.
- `holds`: how many samples the Mac holds of each kind of data, by the kind's name. The iPhone draws Data categories from it: its own count of what it read isn't always whole (a sync iOS ended before it saved its counts, or an install from before counting), and it then showed no bar at all. Left out by a Mac from before it; the iPhone then uses its own count when that is whole.

`received` and `missedHistory` aren't about Verify (nor are `sources` and `holds`, which populate the iPhone's data and source views). They ride in the report because it is the one message the Mac signs for the iPhone; in particular, `received` and `missedHistory` replace trusting the relay's own status fields. All of these are optional keys, so the format stays 2: older iPhones ignore them, and older Macs omit them without claiming anything.

The Mac seals it with the dataset key and signs it with its own key, as an envelope: producer the Mac, stream the Mac's ID, sequence its creation time in milliseconds ([envelope-format.md](envelope-format.md)). A fresh report is made after every receive that compared summaries, applied a manifest, or applied envelopes that came from the relay, and when the Mac makes a new request for the whole history. And when the iPhone asks for it over the direct link after other batches were applied: the Mac first applies what just arrived, then makes the report again, so what it says it holds is current. It travels two ways:

- **Direct link:** the iPhone sends frame 6, and the Mac answers frame 7 with the report ([direct-link.md](direct-link.md)). An older Mac drops the connection at a frame it doesn't know, which reads as no report.
- **Relay:** the Mac leaves it with `PUT report`, only when it changed, and the iPhone collects it with `GET report/{mac}` ([relay.md](relay.md)). A report the relay didn't take (it was out of reach) is left again on the Mac's next poll, until the relay has it.

**This is the simplest secure reverse channel.**

- It reuses the envelope format, the Mac's signing key and the key the iPhone already trusts for receipts.
- Avoiding a reverse channel altogether would mean the iPhone always sends a manifest with every summary. That is about 22 bytes per sample, which adds up to tens of megabytes for a multi-year history at every full check. And missing samples would still need the iPhone to learn which months to resend.

The iPhone opens a report only with a keyring that trusts just the paired Mac's key, and checks that the producer and the report's Mac ID are that Mac. It ignores anything else: a report signed by the iPhone, by another key, for another dataset, tampered with, or not a report at all.

**Freshness and repeats.** The iPhone's `VerifyLedger` keeps:

- the newest report taken from each device, by its `createdAt`. An older report from the same device, such as one a relay replays, is ignored;
- the check batches sent and not yet listed by a report, by sequence number in the current stream. Starting over drops them: a new stream's checks are all that matter. When a report lists its full 1,000, checks older than all of them stop waiting, so nothing waits forever, but they were never confirmed: the answer they end in counts them as `unconfirmed`, and isn't a match. No later report can list them, so every later answer keeps counting them, through the repairs' reports too, until a new run's checks (a verify, not a repair's fresh summaries) or a new stream replace the answer;
- the differences dealt with, keyed by metric, period and the summary they answer. A report fetched twice repairs each difference once. A difference counts as repaired only once its manifests are in the outbox, which sends them even if this send fails; one cut short (the iPhone locked, Health kept changing) is tried again with the next report. One the iPhone can't vouch for (below) is skipped for that check and shown as not repaired;
- `awaiting`: since when checks or repairs have waited. Nothing waits once every check sent is answered and every difference of the last answer is dealt with.

**When the iPhone asks.**

- After a user-started verify, the iPhone polls every three seconds while the Mac compares, for up to three minutes (`AnswerWait`), and the sync card reads "Verifying · Your Mac is comparing" with Stop. A full-history check on a large database can take a minute or more on the Mac, so polling for up to three minutes avoids clearing the status card before comparison finishes. Stop cancels the wait along with any ask or repair under way, and nothing of a report is taken in after that. Leaving the app cancels it too, since iOS gives little time there, and the sync that runs when you return carries it on. What is unanswered stays in the ledger.
- Otherwise it asks once, after any sync that ended with everything sent, while checks are unanswered.
- A verify cut short still asks: the engine's progress carries the sequence numbers of the checks it queued.
- While sends skip an unreachable Mac, asking skips it too, and goes to the relay rather than wait out the timeout.

**Repairs per sync.** It makes at most four, one at a time; the next report lists the rest.

## When it runs

- **On demand:** Sync › Verify… on the iPhone, for the last 30 days, the last year or everything. It shows like Sync now: a Live Activity or iOS 26's card, titled "Verifying", with Stop.
- **In the background:** the scheduled refresh (about hourly when iOS allows) runs a little, only while charging and not in Low Power Mode. It doesn't run while checks wait for an answer, unless a day has passed, since a Mac from before Verify never answers.
  - It checks the last two months once a day, because recent data still changes.
  - Otherwise it checks one older month, going back a month each time and starting over at the earliest date sent (`VerifyLedger.Rolling`).
  - Either way it reads one or two months of every kind, never the whole history.

## Showing it

- **Mac, Settings › Storage › Verified:**
  - a headline: "Verified 191 kinds · Jan 2022 – Oct 2026", or "Verified 189 of 191 kinds", counting only kinds whose every checked month matched;
  - when the last check was;
  - up to six differing months, then "N more", those where the Mac has more first. Each has its name and month, then either "iPhone 120 · Mac 118" or "Values differ" with "Repairing" or "Not repaired", or "Mac has more" in orange with Remove from Mac… and the hint "Your Mac has N samples Health doesn't. This can happen while an iPhone is still restoring from iCloud.";
  - each month samples were removed from, with how many, Undo, Delete for Good…, and until when they are kept.
- **iPhone, the Sync section:**
  - "Checking with your Mac" while waiting;
  - "Every month checked matches" with the time, only when no month differs, repaired or not, and every check was confirmed (`Answer.isMatch`);
  - "N months differ · repairing";
  - "N months differ · not repaired", pointing to the Mac's list, when the Mac gave up on them, the Mac has more, or the iPhone can't vouch for them, or "N months differ · M not repaired" for both;
  - "Some checks didn't reach your Mac · verify again", when nothing differs but a full report retired checks it never listed.
  - under it, when and how much the last run covered (for example, "Yesterday, 2,400 months across 55 kinds": a month counts once for each kind checked in it), and a strip of every year of the history, one piece a year with the first and last year written: green where every month checked in the year matches, amber for a year with a month that differs or that nothing vouches for (checks went unconfirmed, or the Mac gave up on months it doesn't name), gray for a year not checked yet. Each year keeps its last result across runs (`VerifyLedger.checkedYears`), so a check of the last 30 days leaves the older years as a check of everything found them; a report with nothing differing turns the amber years green. A year the report names, by a difference or in `unrepaired`, is amber wherever it is; months the Mac only counts make every year amber. The ledger also keeps what the last run covered (`VerifyLedger.covered`, from the run's `kinds` and `months`).

  It doesn't say the Mac matches Health, since kinds can be skipped.

## Cost

On Apple silicon, the Mac compares a million heart rate samples (several years of readings, in one batch) in about 1.5 s. That runs inside `apply`, so it holds the inbox and the dashboard's queries meanwhile; across a few million samples that is several seconds in total, spread over one batch per kind. A month's manifest takes tens of milliseconds, since it works the month's result out again. The iPhone's totals ran at roughly 740,000 samples a second on a Mac; on a phone it is slower, and HealthKit's read costs more than the totals.

## Known limits

- **A partial Health restore** can't tell a sample not restored yet from one deleted. The Mac keeps both and shows "Mac has more"; you decide, and should wait until the restore is done. Once Health has the sample again, the next sync or repair sends it and the month matches.
- **Deleted oldest months.** A month older than everything Health shows of a kind gets no manifest, even when its samples really were deleted and the deletion never reached the Mac. It stays "Not repaired", and can't be removed from the Mac's list.
- **Unsharing medications.** A medication you stop sharing hides its doses from HealthKit, so a repaired month with other doses shows that medication's doses as "Mac has more".
- **The Mac's list** shows at most 200 differing months, those where the Mac has more first.
- **Two iPhones on one dataset:** no Verify, as above.
- **A month given up on** after two repairs stays "Not repaired" until a later check matches.
