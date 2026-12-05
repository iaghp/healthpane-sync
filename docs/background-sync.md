# Syncing after you leave the app

A first sync of years of Health data can take thousands of batches and millions of samples. iOS suspends an app about 30 seconds after it leaves the screen, so long syncs can't finish if you have to keep HealthPane open. This note covers how a user-initiated sync keeps going, and how it shows on the Lock Screen and in the Dynamic Island: iOS's own progress card when iOS keeps it running, HealthPane's Live Activity otherwise.

## Which syncs

A sync **you start** with the app in the foreground:

- the whole-history sync (after pairing, and each time the app opens while the history hasn't all gone),
- Sync now,
- Verify: the last 30 days, the last year or everything ([verify.md](verify.md)),
- Send again: chosen categories over a period (a resend; see [sync-format.md](sync-format.md#sending-a-period-again)), or Everything over All time, which starts over and sends the whole history.

Background syncs (Health wakes, the scheduled refresh, wake-ups from the Mac) and the quick sync on every app open don't qualify: iOS only allows the task and the Live Activity to start from the foreground, and the user didn't initiate them. The rule is in `PhoneModel.syncOnce`.

## How often Health wakes the app

The app asks HealthKit for background delivery of every type it reads (`HealthKitSource.observeChanges`), and each wake runs a sync of the types that changed. How often depends on the type, by one rule in the catalogue (`HealthMetric.wakesImmediately`):

- **At most hourly: measurements** (quantity types), 73 of the 195 catalogue types, except body measurements and nutrition. These are what sensors record all day: high-volume metrics such as active and resting energy, heart rate, physical effort, walking and running distance, steps, stand minutes, sound levels, and continuous glucose readings. Waking on each new sample costs battery for data nobody is looking at yet. HealthKit already holds some of them, such as step count, to hourly whatever the app asks (`HKHealthStore.h`).
- **At once: everything else**, 122 types (121 observable HealthKit sample types plus the medication list, which refreshes when medication doses change): body measurements and nutrition (logged by hand, and expected to show up), every category type (sleep, symptoms, cycle tracking, heart and hearing events, mindful minutes), workouts, workout routes, and medication doses, which are infrequent.

One category type is frequent too: stand hours (`appleStandHour`), written about once per waking hour, so by this rule it wakes the app about hourly on its own schedule. It stays immediate to keep the rule simple.

Opening HealthPane on the Mac wakes the iPhone anyway once a wake path is configured ([wake.md](wake.md)), and opening the iPhone app syncs everything, so data you look at is fresh either way. Not yet verified on a device: that asking again with a lower frequency replaces the `.immediate` an earlier version registered (registrations persist across launches), and how many wakes a day this saves.

## Keeping it running (iOS 26)

On iOS 26 and later the app submits a `BGContinuedProcessingTask` (BackgroundTasks) as the sync starts. iOS then keeps the app running after you leave and shows its own progress card on the Lock Screen and in the Dynamic Island, from which you can also stop it. The card can't be hidden, so while it shows HealthPane's Live Activity doesn't (below).

Facts from the iOS 27.2 SDK headers and Apple's article "Performing long-running tasks on iOS and iPadOS":

- **Identifier.** The request's identifier must start with the bundle ID, and `BGTaskSchedulerPermittedIdentifiers` must list it in wildcard form (header): the bundle ID followed by `.sync.*`. The app registers and submits the concrete one, the bundle ID followed by `.sync.health`, as Apple's article does; that the wildcard entry permits it is from the article and sample code, not the headers, and not yet verified on a device.
- **Registration.** Continued-processing tasks are exempt from "register before launch finishes", but registering the same identifier twice ends the app (header). The app registers its one identifier once, in `PhoneAppDelegate.didFinishLaunching`, on the main queue, and only submits if that worked.
- **Background modes.** None added to the existing `fetch` and `remote-notification`. Apple's article doesn't mention one, but the headers list a missing background mode among the reasons a submission is refused, so this is not yet verified on a device.
- **Submission** only works with the app in the foreground. The strategy is `.fail`: if iOS can't start it now, the sync carries on as before iOS 26 rather than starting a task later for a sync that has ended. Submission is also refused with Background App Refresh off.
- **Progress** goes through the task's `progress` (`NSProgressReporting`), which draws the card's ring: kinds of data read out of kinds to read; before reading starts, while the sync only sends what earlier syncs left, batches sent out of batches to send. iOS may expire a task that looks stuck.
- **The card's text** (`updateTitle(_:subtitle:)`): the request starts it as "Syncing" (or "Sending again") over "Getting ready"; then the title says what's happening ("Reading Heart Rate", "Sending to your Mac") over kinds read and samples ("87 of 191 · 1.4M samples"), never batches waiting. The last update, just before the task completes, gives how it ended ("Synced", "Paused while iPhone is locked"). The card's icon is the app icon.
- **Expiry.** The expiration handler (iOS, or stopping the task from the system card) cancels the syncs and completes the task as unsuccessful. Canceling is safe: anchors are saved per page, so the next sync carries on. A resend keeps no place, so it doesn't carry on: its activity ends as stopped ("Start it again to finish") rather than paused, and what it had read still sends.
- **Completion.** When the sync ends, the task completes, as a success only when everything was sent.
- **Stop.** The app's own Stop button, shown while a resend runs, ends that resend and its task (as unsuccessful), and nothing else: a sync queued behind it, such as a Health wake's, still runs and reads its types before the wake is answered. Only iOS's expiry (including stopping the task from the system card, which the app can't tell apart), or forgetting the Mac, stops every queued sync.

The app's ordinary background time (`BackgroundTime`, a `beginBackgroundTask`) still wraps every sync. Its expiry cancels syncs when no continued task is running; while a continued task runs it does nothing, because the task keeps the app alive and only the task's own expiry should stop the sync.

Earlier iOS keeps the standard behavior: about 30 seconds after leaving, then paused until the app opens again.

## Verifying in the background

The scheduled refresh also runs a little of Verify ([verify.md](verify.md)) after its sync, only while the iPhone is charging and not in Low Power Mode: the last two months once a day, otherwise one older month, going back a month each time. Each reads one or two months of every kind, never the whole history. A verify started from Sync shows like Sync now, titled "Verifying", with Stop.

## A locked iPhone

HealthKit refuses reads while the iPhone is locked (`errorDatabaseInaccessible`), shortly after it locks. So the task keeps a sync going while you use other apps, not while the phone sits locked. A read that hits the lock ends the sync: what was read is already sent or queued, the card (or the Live Activity) says "Paused while iPhone is locked", and the app says to open it to carry on. It doesn't resume by itself on unlock: by then iOS has usually suspended the app, so only opening it is promised.

**Carrying on.** When a user-started sync (Sync now, Send everything again, Send again, Verify) is cut short by the lock (HealthKit's `errorDatabaseInaccessible`, or iOS stopping the app while protected data is unavailable), the iPhone keeps what it was doing (`PausedSync`) and posts one notification, "Sync paused" (or "Send again paused", "Verify paused"): "Your iPhone locked. Tap to carry on." Tapping it opens HealthPane and starts that sync again, with what it had left: a resend or a verify reads only the kinds it hadn't finished, and Send everything again carries on as a sync, without starting over again. The Sync section shows the same, "Paused when your iPhone locked" with Carry on, so it works without the notification too. A later pause replaces the notification; carrying on removes it, and so does a sync that finishes what a paused Sync now would have done. HealthPane asks to notify when you first start a long sync (Send again, Verify or Send everything again), not at launch. A background wake that meets a locked iPhone is normal: it notifies nothing, and its diagnostics line says `locked` rather than `failed`.

## The Live Activity

It shows only where there's no system card: before iOS 26, or when iOS refused the continued task (busy, Background App Refresh off). The rule is `SyncSnapshot.showsLiveActivity(continuesInBackground:)`, tested in the package; the app decides as it submits the task, since with `.fail` a submission that goes through starts now. When iOS takes the task, any activity an earlier sync left is cleared, so it doesn't sit under the card. If the task later expires, the sync stops with it; the app is in the background by then, where iOS doesn't let it start a Live Activity, so nothing shows on the Lock Screen and the app says what happened when opened.

A widget extension (`Apps/LiveActivity`, its bundle ID the app's followed by `.LiveActivity`) draws it; the app starts, updates and ends it (`Apps/iPhone/SyncActivity.swift`). `SyncActivityAttributes` (in `Apps/SyncActivity`, compiled into both) carries whether this is the whole history; its content state is `SyncSnapshot` from `HealthPaneSync`, built from `SyncEngine.Progress` and tested in the package.

What it shows: the kind of data being read with its category's symbol, kinds of data read out of kinds to read on a flat bar, and samples read (compact, such as 1.4M). One color at a time: the category's while reading, as in the Health app, otherwise the phase's (accent while sending, orange paused, green done, red stopped). Text is primary and secondary on the system's background: no tint before iOS 26 (white or black with the appearance), a clear tint from iOS 26, because with none iOS draws an opaque dark background there and a clear one shows the glass, which follows light and dark (from two third-party reports, not yet verified on a device). Never a percentage or time left within a kind: Health can't count a kind's samples before reading them. No batches waiting either: while sending it comes and goes with every batch.

It shows no Health values, only the names of kinds of data and counts, but it is on the Lock Screen, where anyone holding the phone can see it. Its content is handed to iOS (ActivityKit), not sent anywhere else.

| State | Says |
| --- | --- |
| Reading | Reading Heart Rate, 87 of 191 kinds |
| Sending | Sending to your Mac (before reading starts, or after) |
| Paused: locked | Paused while iPhone is locked. Open HealthPane to carry on. |
| Paused: in the background | Paused. HealthPane stopped in the background. Open it to carry on. |
| Paused: Mac unreachable | Waiting for your Mac. What's read is saved and sends next time. |
| Done | Synced, or Sent to your relay when the Mac was out of reach |
| Failed | Sync stopped, with the reason |

Lifetime:

- **Start** when a qualifying sync starts, after ending any activity an earlier sync left. Nothing happens if Live Activities are turned off.
- **Update** at most once a second (the app's own progress refreshes five times a second), and at least once a minute while running.
- **Stale date** two minutes ahead on every update. If iOS suspends or ends the app without warning, the activity goes stale and shows as paused, never a frozen "Reading".
- **When background time runs out** without a continued task, the activity is ended as paused before the app is suspended.
- **End** with the final state. A finished sync dismisses after 15 minutes; one that stopped short stays until dismissed (iOS removes it after about four hours), since it asks you to open the app. Forgetting the Mac removes it at once.

Presentations: Lock Screen and banner; Dynamic Island compact (category symbol, "87/191"), minimal (a ring of kinds read around the symbol) and expanded (symbol, title, count, bar and footnote). Numbers use monospaced digits; text uses text styles for Dynamic Type; number changes skip their animation with Reduce Motion; each presentation has a spoken summary for VoiceOver.

## Not yet verified

A sync with the continued task has run on an iPhone (iOS 27), which showed the system card and the Live Activity together. Still to check on a device: starting a first sync and leaving the app shows one card only, the system's; using other apps for a while; the Lock Screen while the phone is locked; stopping the task from the system's UI; and a long single kind (heart rate), to see whether iOS thinks the task is stuck.
