# Relay API

The relay is a small server you host yourself. The iPhone leaves sealed envelopes on it, and your Macs pick them up, even when the phone and the Mac are never online at the same time.

It stores envelopes and passes them on. It can't read or change them: it never has the dataset key or any device's signing key (see [envelope-format.md](envelope-format.md)). It checks only that each upload parses as an envelope for the dataset in the URL.

To run one, see [self-hosting.md](self-hosting.md). The server is in `Relay/`, and again in `RelayWorker/` for Cloudflare Workers ([below](#the-relay-on-cloudflare-workers)). The client, in `HealthPaneSync`, is `RelayTransport` for the API itself, `RelayAccount` for signing up, `FallbackTransport` for the iPhone (straight to the Mac when it can, the relay when it can't), and `RelayInbound` for the Mac (it collects into the same `EnvelopeFolder` the direct link writes to, then acknowledges).

## Tokens

Each device has its own relay token, made with `RelayToken.generate()` and kept in its Keychain. Requests carry it as `Authorization: Bearer <token>`. The relay stores only its SHA-256 (`RelayToken.hash`), and a device registering another one sends only that hash, so a token never leaves its own device except to authenticate.

A relay token only lets a device use the relay. It can't open anything.

The relay's operator picks a **setup token** when starting it, of at least 16 characters: the Swift relay doesn't start with a shorter one, and on Workers a shorter one registers nothing. It can register (or re-register) a device in any dataset, and nothing else: it can't push, pull or remove. A registered Mac can also add or remove devices of its own dataset. An iPhone's token can't: it only sends, so one that leaks can't replace a Mac's token, make itself a Mac and acknowledge envelopes the real Mac hasn't collected, or remove a device.

An iPhone's token is for one relay, and has its own Keychain entry (`RelayToken.keychainAccount`). Pairing with a Mac that names a relay the iPhone has no token for makes a new one, saved once the Mac confirms, so a relay is never handed a token that works on another. Saving it leaves the current pairing's token alone, so a pairing that fails partway, or an app stopped in the middle, can't leave the earlier pairing holding the wrong token. A legacy single-key token saved under the old account name is associated with the paired Mac's relay.

How the apps use it (`RelayAccount` in `HealthPaneSync`):

1. You enter the relay's address and setup token once, in the Mac app. The Mac signs up with `RelayAccount.signUp`, which makes its token and registers the hash.
2. When the iPhone pairs, it makes its own token and sends only the hash in the pairing request. The Mac registers it with its own token. The phone never sees the setup token.
3. A second Mac, or one that lost its token, signs up the same way. With several devices, every device of a dataset uses the same relay or none ([devices.md](devices.md#pairing-another-device)), and a device forgotten on the iPhone is revoked here by a remaining Mac when it applies the iPhone's new device list.

A request's sender is checked again as it is acted on. Reading a request's body takes time, and the sender can be removed, or its token replaced, meanwhile: a Mac being removed must not finish a request that registers it again. `Relay/` writes a registration only while the sender is still a Mac of the dataset, in one statement; `RelayWorker/` looks the sender up again after every body it reads.

Anyone with the setup token can add a device to a dataset. That device can download sealed envelopes it can't open, and, as a Mac, acknowledge them so they're deleted early. So treat the setup token like the server's password.

## Endpoints

Dataset and device IDs are UUIDs. Every `/v1/datasets/…` request needs a token registered for that dataset; a token for another dataset gets `401`.

| Request | What it does | Answers |
| --- | --- | --- |
| `GET /v1/health` | Liveness check. No token. | `200 ok` |
| `POST /v1/datasets/{id}/devices` | Register a device, or replace its token. JSON body: `{"deviceID", "role": "phone" or "mac", "tokenHash"}` | `204`; `401` without the setup token or a token registered for this dataset; `403` from a phone |
| `DELETE /v1/datasets/{id}/devices/{deviceID}` | Revoke a device: a removed Mac or a lost phone | `204`; `403` from a phone |
| `POST /v1/datasets/{id}/envelopes` | Store one envelope. Body: the envelope's bytes | `201 {"position"}` when new, or when it is a stored batch under another signature ([below](#two-copies-of-one-batch)); `200` when exactly these bytes are already stored; `409` when the batch ID is stored with different contents; `400` if it isn't an envelope for this dataset; `413` over 1,000,000 bytes; `507` when the dataset already holds all the relay keeps for one ([below](#how-much-one-dataset-holds)) |
| `GET /v1/datasets/{id}/envelopes?after=&limit=` | Envelopes after a position, oldest first. `limit` defaults to 100, at most 500 | `200 {"envelopes": [{"position", "data"}], "next", "hasMore"}`, with `data` in base64; `410 {"resumeAfter"}` when history is missing (see below) |
| `POST /v1/datasets/{id}/acks` | A Mac reports it has applied everything up to a position. JSON body: `{"position"}` | `204`; `400` beyond what this Mac has been sent; `403` from a phone |
| `GET /v1/datasets/{id}` | The dataset's history | `200 {"floor", "latest", "resyncRequested", "acknowledged"}` |
| `POST` / `DELETE /v1/datasets/{id}/resync` | Sets and clears `resyncRequested`. Kept for iPhones on earlier builds: a current iPhone doesn't read it (see below) | `204` |
| `PUT /v1/datasets/{id}/push-token` | A phone gives its Apple push token, for itself only, replacing any earlier one. JSON body: `{"token": lowercase hex, "environment": "development" or "production"}` | `204`; `400` if the token isn't lowercase hex; `401` if the phone was removed meanwhile; `403` from a Mac |
| `POST /v1/datasets/{id}/wake` | A Mac asks the relay to wake the dataset's phones (see below) | `204` when Apple accepted a push for at least one phone; `403` from a phone; `409` when no phone has registered a push token; `429` within a minute of the last wake; `501` when the relay has no Apple push key; `502` when Apple accepted none |
| `PUT /v1/datasets/{id}/report` | A Mac leaves its latest Verify report for the phone, replacing its last. Body: a sealed envelope, at most 256 KB | `204`; `400` unless it is an envelope of this dataset produced by this Mac; `403` from a phone |
| `GET /v1/datasets/{id}/report/{deviceID}` | The report that Mac left | `200` with the bytes, or `404` |

## Order and cursors

A **position** is the relay's own arrival number. It only goes up and is never reused, so a Mac saves the `next` it was given and asks for envelopes `after` it. Positions say nothing about the phone's clock or the batch's sequence number; the Mac's receiving rules ([sync-format.md](sync-format.md)) handle sequence. `RelayTransport` wraps the position in its `SyncCursor`.

A position belongs to one relay. The Mac saves it with the relay's address (`RelayInbound`), and one saved for another address is not used: on a relay it didn't come from it would be ahead of anything stored, which reads as missed history (below) and makes the iPhone send everything again, or, within that relay's history, skip what is before it with no gap reported. A cursor file saved without an address is treated as belonging to the current relay, and is deleted when you switch or remove the relay (`RelayInbound.relayChanged`).

## When envelopes are deleted

- Once **every Mac in use** of the dataset has acknowledged an envelope. A Mac that has never acked holds everything back from then on. Revoking a Mac stops it holding anything back.
- **A Mac in use** is one that has asked the relay anything in the last 14 days (`RELAY_ABSENCE_DAYS`, or `ABSENCE_DAYS` on Workers). One that was wiped, sold or left in a drawer would otherwise keep every envelope until the retention period, and on a relay with a cap fill it for the Macs that are in use. If it comes back, its position is before `floor`, so it is told it missed history (below), and the iPhone sends it what it lacks from the copies it kept. With no Mac in use at all, nothing is deleted this way: someone with one Mac who is away for three weeks still finds everything. What such a Mac held goes at the next acknowledgement, removal or upload. The upload matters: the Macs in use have acknowledged all there is and send nothing new to delete on, so on a relay with a cap a full dataset would otherwise refuse every upload until the retention period.
- After the retention period (90 days by default, 30 on Workers), acknowledged or not, at the next upload: nothing runs on a timer, so a relay nobody uploads to keeps what it has. Retention deletes envelopes only; a device's registration, its push token and a Mac's report stay until the device is removed.

With several devices ([devices.md](devices.md)) every receiver registers as a `mac`, so the relay holds each envelope for all of them with no change here. A device added beside others starts its cursor at `floor`, not at the beginning, once the roster tells it to copy the history from another device, so it doesn't ask for history from before it joined. If it pulled before the roster arrived, it got the `410` below and asked; the iPhone counts a request made within a day of adding a device as answered.

Old envelopes are cleaned up whenever something new is stored, so the relay needs no background job.

`acknowledged` is the lowest position every Mac of the dataset has acknowledged, or 0 with no Mac. It is the relay's own bookkeeping, for deciding what to delete. The phone doesn't use it to say its data is on the Mac: see [What the iPhone believes](#what-the-iphone-believes).

A Mac can acknowledge only up to the last position the relay has sent it, so a bad cursor can't delete envelopes it never received. Asking from a position with nothing after it sends nothing, and so moves nothing.

## Two copies of one batch

An envelope ends with its signature, which the relay has no key to check, and an ECDSA signature has a second form that is as valid as the first. When a batch is stored and a copy arrives that differs only in the signature, the relay keeps both, each at its own position. Refusing the second would let anyone with a token for the dataset who saw an envelope on the local network upload a copy first and keep the iPhone's own out. A Mac skips a copy whose signature doesn't verify, and applying a batch twice changes nothing. The same batch ID with different contents is still `409`.

## How much one dataset holds

A relay keeps only so much for one dataset, counted over the envelopes waiting: 2,000 MB by default on the Swift relay (`RELAY_MAX_DATASET_MB`), 20 MB on Workers (`MAX_DATASET_BYTES`). An upload that would pass it gets `507`; a repeat of an envelope already stored still gets `200`. The iPhone treats `507` as any failed send: the envelope stays in its outbox and goes again at a later sync, so the cap loses nothing and makes no gap. Room comes back when the Macs acknowledge, or after the retention period.

## Missed history and resync

For each dataset the relay keeps two numbers that survive deletion: `latest`, the highest position it has ever stored, and `floor`, the highest position it has ever deleted.

A pull is answered with `410 Gone` and `{"resumeAfter": floor}` when the cursor is:

- **before `floor`:** something after it was deleted. The Mac was away longer than the retention period, or it was paired after other Macs had acknowledged and pruned those envelopes.
- **after `latest`:** the cursor came from another relay, or this one was wiped.

In either case the Mac can't catch up from the relay alone. `RelayTransport.pull` throws `historyUnavailable(resumeAfter:)`, and the Mac then:

1. Saves `resumeAfter` as its cursor and keeps pulling, so it gets everything the relay still has (`RelayInbound`).
2. Makes a request for the whole history: the time, in its signed report as `missedHistory` ([verify.md](verify.md#the-macs-answer)), left on the relay. A new request at most once a day, however often the relay says history is missing. A gap found within a day of the last request isn't dropped: the Mac keeps when it was found, checks on every poll, and makes the request when the day is up, since the iPhone may already have answered the earlier one and no later poll finds the gap again (`VerifyReport.missedHistory(published:lastGap:now:)`).
3. Calls `requestResync()`, which sets `resyncRequested`, for an iPhone on an earlier build.

The phone reads the Mac's report when it syncs. If it carries a `missedHistory` the phone hasn't answered, it first looks at what it kept: a copy of every batch a relay took, held until the devices it was for vouch for it (`KeptBatches`; [devices.md](devices.md#what-the-iphone-keeps)). What that Mac missed is what the relay took for it and its report doesn't list. When every one of those is still kept, the phone queues the same sealed bytes again for that Mac alone, and the other devices get nothing twice. Otherwise it starts a new stream from scratch (a full re-read of Health), which goes to every device. Either way it remembers that time, so the same request, repeated in later reports or replayed, is answered once. Sending one Mac its kept batches answers that Mac only, and is limited to once a day for that Mac; starting over answers every device. It does so at most once a day whatever the reports say, as a Mac asks at most once a day: a paired device that dates a new request in every report can't make the phone send its whole history at every sync. A request made within the day is answered when the day is up. Starting over sends everything to every device, so it answers what any of them asked before it. For a day after a device is added, that device's own requests count as answered ([devices.md](devices.md)); another device's don't. A resend (Send again) leaves the request for the next ordinary sync: it sends what you chose, on the current stream. The new stream arrives as ordinary envelopes after `latest`, and the Mac's receiving rules ([sync-format.md](sync-format.md)) let it supersede what was missed.

## What the iPhone believes

Two things the iPhone needs to know are about the Mac, and it takes them only from the Mac: its report on the relay, sealed with the dataset key and signed with the key the iPhone scanned when pairing.

- **Whether the Mac has what the iPhone left on the relay.** The iPhone notes each batch the relay takes, by stream and sequence number (`LeftOnRelay`). The report's `received` names every batch the Mac has applied, and the iPhone ticks its own off against it. It stops saying "Sent to your relay" only when none is left. A batch that reached the Mac over Wi-Fi later says nothing about an earlier one still on the relay, so the Mac's newest batch number alone wouldn't do. The Mac leaves a report again on every poll until the relay has it, so a failed upload doesn't leave the iPhone waiting.
- **Whether the Mac missed history and wants everything again:** `missedHistory`, above.

The relay's own `acknowledged` and `resyncRequested` are never acted on. They cost nothing to forge for the relay, for whatever ends HTTPS in front of it, and (for `resyncRequested`) for anything holding a token of the dataset. Acting on them would show data as on the Mac that never arrived, and could make the iPhone re-read and resend its whole history on every sync. A relay can still withhold the report, which only keeps the iPhone saying less than is true, or tell the Mac that history is missing, which costs one full resend a day at most.

A Mac from before this leaves both out of its report, so an iPhone that has updated keeps saying "Sent to your relay" and doesn't start over by itself (Send everything again still does). Update the Mac with the iPhone, or before it.

## Waking the phone

iOS runs the iPhone app only now and then in the background, so a Mac that wants fresh data can ask the relay to wake it with a silent push. This is optional: it needs an Apple push key on the relay (see [self-hosting.md](self-hosting.md#waking-the-iphone-optional)). Without one, `wake` answers `501`, `RelayTransport.wakePhones()` throws `pushNotConfigured`, and everything else works as before.

- **What the relay stores:** each phone's push token and its environment (`development` for builds run from Xcode, `production` for TestFlight and the App Store), and when each dataset was last woken. The phone sends its token with `RelayTransport.registerPushToken` each launch, because iOS can change it. Revoking a device deletes its token.
- **What it sends:** one push to each of the dataset's registered phones that has a token, `apns-push-type: background` at priority 5, expiring after 5 minutes because a late wake is no use. The payload is only `{"aps":{"content-available":1},"healthpane":{"source":"relay","sentAt":<unix seconds>}}`. It never carries Health data, which the relay doesn't have.
- **Rate limit:** one accepted wake per dataset per minute. Another within the minute gets `429` and sends nothing. The Mac holds back on its own side too.
- **Failures:** the relay logs what Apple answered, by device ID, never the token. It answers `204` if Apple accepted the push for at least one phone, and `502` if it accepted none; a `502` doesn't use up the minute, so the Mac can retry at once. When Apple says a token is dead (`410`, or `400 BadDeviceToken`), the relay deletes it; the phone registers a fresh one on its next launch.

The app's bundle ID (the push topic) comes from the relay's settings, never from the phone.

## Verify reports

Verify's report travels from the Mac back to the phone ([verify.md](verify.md)): the months whose summaries differed, which the phone then sends again. The relay keeps one per Mac, replaced whenever the Mac leaves a new one, and deletes it when that Mac is revoked. It is a sealed envelope signed by the Mac, so the relay sees only its header and size. The phone checks the Mac's signature before acting on it and ignores one older than the last it took, so a relay that replays an old report causes nothing, and one that withholds it only delays repairs.

## The relay on Cloudflare Workers

`RelayWorker/` is a second implementation of this API, in TypeScript, for people with no machine that stays on ([self-hosting.md](self-hosting.md#cloudflare-workers)). It answers every request above as `Relay/` does, with these differences:

- **Each dataset has its own store:** a Durable Object with its own SQLite database, named after the dataset ID. One dataset's requests run one at a time, and nothing in one can reach another. Positions therefore count per dataset.
- **A dataset nobody has registered a device for stores nothing.** Its tables are made by the first registration, which needs the setup token, so strangers trying IDs can't make the relay keep something for each.
- **A smaller cap per dataset:** `MAX_DATASET_BYTES`, 20 MB by default ([above](#how-much-one-dataset-holds)).
- **Retention is 30 days** by default (`RETENTION_DAYS`), and a Mac counts as away after 14 (`ABSENCE_DAYS`).
- **Only over HTTPS.** Cloudflare answers a `workers.dev` address at `http://` too, where a relay token would cross the network in the clear, so a request over `http://` gets `400` before anything is looked up. Not a redirect: the token has been sent by then, and a refusal shows the wrong address at once. `localhost` is let through for `wrangler dev`.
- **Waking** works as on `Relay/` once the relay has an Apple push key: the four `APNS_*` values, `APNS_KEY` holding the `.p8` file's contents as a secret ([self-hosting.md](self-hosting.md#waking-the-iphone-from-cloudflare-workers)). Without all four, `wake` answers `501`, and also when the key can't be read. The signed token that authorizes requests to Apple is kept in the dataset's database for 50 minutes, not in memory: the object is put to sleep between a Mac's wakes, and a new token each time would be more often than Apple allows. It is kept with the hash of the key that signed it, so a key the operator puts right is used at once, and it is dropped when Apple says it is invalid or expired. The once-a-minute limit is kept there too, and is claimed before the token is signed, so two Mac apps asking at once send one push. The three values beside the key are trimmed, since one piped into `wrangler secret put` ends in a line break. So each dataset signs its own token, which is fine for a household and one more thing a relay for many people has to solve.
- **Still the setup token:** one relay is for one household, or for people who share that token. Self-service signup without a shared setup token, plus per-client rate limiting, would be needed before operating a multi-tenant public relay.

Both are held to the same behavior two ways. `RelayWorker/test` repeats the tests in `Relay/Tests` request for request. And the tests in `Relay/Tests` that use the apps' own client run against any relay already running, with `HEALTHPANE_RELAY_URL` set to its address:

```sh
HEALTHPANE_RELAY_URL=http://127.0.0.1:8787 swift test --filter 'phoneToMacThroughTheRelay|verifyReportsThroughTheRelay|healthDataReachesTheMacThroughTheRelay'
```

That relay must use the tests' setup token (`test-setup-token-0123456789`). A change to this API is made in both, with a test in both.

## What the relay can and can't do

The relay, or anyone who takes it over, can see envelope sizes and timing, the dataset and device IDs in headers, and the phones' push tokens, and can delete or withhold envelopes. It can't read Health data, or change or forge an envelope without the Mac rejecting it. It can't make the iPhone believe the Mac has data it doesn't, and it can make the iPhone send everything again once a day at most ([What the iPhone believes](#what-the-iphone-believes)). A stolen relay token can upload junk or download sealed envelopes, but can't decrypt them or get them accepted by a Mac; a stolen iPhone token can't touch the dataset's devices either.
