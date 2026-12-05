# More than one device

This page describes how one iPhone sends to several devices: multiple Macs today, and Windows, Linux, or web clients later.

One iPhone owns a dataset: it alone reads Health, holds the dataset key and decides who gets it. Every other device is a **receiver**: it shows its own QR code, the iPhone scans it, and from then on it gets the same sealed envelopes as every other receiver. A Mac is the only kind of receiver today, in two apps: HealthPane for Mac, with the dashboard, and HealthPane Receiver, which only receives. Both can be on one Mac, each paired as a device of its own. A Windows, Linux or web client is another receiver of the same envelopes, with nothing new in the format.

Still one iPhone per dataset. Two iPhones writing one dataset is not part of this.

## What changes, in short

| Question | Answer |
| --- | --- |
| How does each device get the dataset key? | From the iPhone, at pairing, exactly as today: sealed with HPKE to the device's own key from its QR code. Older key versions, and later ones, come in the **device list** the iPhone sends after pairing, each sealed to that device. |
| How do devices learn about each other? | The iPhone sends a signed **device list** (the roster) whenever it changes. Each receiver keeps it. It names every receiver with its public keys, so a new device can check a seed from another one. |
| Does the relay hold envelopes for every device? | Already: it keeps an envelope until every registered receiver (`role: mac`) has acknowledged it. No relay change. |
| Does the iPhone hold envelopes for every device? | Yes. An envelope leaves the outbox once every device has it: a signed receipt from that device, or the relay took it for a device that uses the relay. Each device has its own place in the queue, so one that is away doesn't hold back the others. |
| How does a new device get the history? | It copies it from a device that already has it (**seeding**), over the local network, instead of the iPhone reading and sending all of Health again. |
| What does "Synced" mean? | Per device: that device confirmed it has everything the iPhone sent. The headline says "Synced" only when every device has; otherwise "Synced to 1 of 2 devices", and the device list says which one is behind and why. |
| What happens when a device is removed? | The iPhone stops sending to it and moves to a new dataset key, which it gives only to the devices that remain. The removed device keeps what it already had and can read no Health data sent afterwards. |

## Pairing another device

Pairing uses the QR code and messages in [pairing.md](pairing.md), with multi-device behavior:

1. **The code names the device.** Invitation version 2 added the device's name ("MacBook Air", at most 64 bytes of UTF-8) and kind (Mac, Windows, Linux, web), so the iPhone can list it. The iPhone still reads version 1 codes, naming them "Mac". Whoever writes a code chooses the name, so the iPhone cleans it as it reads the code, not only as a Mac makes one: it is cut to 64 bytes, and control characters, line breaks and bidirectional control characters are dropped.
2. **Pairing adds, never replaces.** The iPhone keeps a list of devices (`devices.json`, below) instead of one `pairedMac`. Scanning a new device's code adds it. Scanning the code of a device already in the list pairs it again in place (a reinstalled Mac), keeping its place in the list.
3. **Only the first device starts the sync over.** Pairing a first Mac starts a new stream so it gets the whole history from Health. With other devices already paired, the iPhone keeps its stream and the new device seeds from one of them (below). When the list was empty (the first device ever, or after every device was forgotten), the iPhone starts over. A device paired again in its place keeps its stream state, since users pair again to update the iPhone's saved address: it doesn't copy the history again, and if it lost its data it asks for everything as before (the relay's `410`, or Send everything again).

**One relay per dataset.** The first device that names a relay sets it. A later device may name the same relay or none; one that names a different relay is refused: "This Mac uses a different relay from your other devices. Set the same relay on it, or none." A device without the relay only gets what the iPhone sends it directly.

When a new device uses the relay, it signs up with the setup token entered on it ([relay.md](relay.md#tokens)), and registers the iPhone's token hash from the pairing request (registering the same hash again changes nothing). Once the roster says it copies the history, it starts its relay cursor at the dataset's `floor` (see [Seeding](#seeding-a-new-device)).

### The iPhone's device list

`devices.json` in the iPhone's Application Support folder replaces the `pairedMac` setting:

```json
{ "version": 1,
  "rosterRevision": 4,
  "devices": [ { "invitation": "<base64 of the encoded invitation>", "added": 815000000 } ],
  "removed": ["7A41C0DE-…"] }
```

- `invitation` is the device's code as scanned: its ID, name, kind, keys and relay.
- `added` is when it was paired (seconds since 2001, as Swift writes a date).
- `keyVersion` and `keySeen`, on a device, are the dataset key it has shown it holds and when that was learnt ([below](#the-device-list-the-iphone-sends-the-roster)). Absent for a device paired before they were kept.
- `removed` keeps every device ID ever forgotten, so the roster can name them.

How far each device has got is kept apart, in `delivered.json`, by the sender (`DeviceFanout`): for each device, the highest sequence of the current stream it has, by its signed receipt or because the relay took it and the device uses the relay, and when. Sending is in sequence order per device, so one number is enough. Losing that file only means sending a device again what it already has, which the receiving rules make harmless. Which batches are on the relay without a device's own word yet is kept per device too (`LeftOnRelay`, by device).

Upgrading from a single-device setup moves `pairedMac` into the list as its only device, and moves its relay tracking to that device, then deletes the old settings. The file is written before the settings are deleted, so a crash in between migrates again to the same result. An envelope still in the outbox counts as not delivered to it, which is true.

## The device list the iPhone sends (the roster)

Whenever a device is added or removed, the iPhone queues a batch carrying the roster through the ordinary outbox, so it reaches every device directly or through the relay, in order with the batches around it. It is signed by the iPhone like any envelope. A batch that carries one is version 4; every other batch stays version 3, so a Mac without this update keeps applying ordinary batches and holds only the roster ([sync-format.md](sync-format.md#the-roster-batch-version-4)).

```json
"roster": {
  "revision": 4,
  "keyVersion": 2,
  "devices": [
    { "id": "…", "name": "Mac mini",
      "kind": 1, "signingKey": "<base64, 33 bytes>", "agreementKey": "<base64, 33 bytes>",
      "keys": [ { "version": 1, "encapsulated": "<base64>", "sealed": "<base64>", "secret": "<base64, 16 bytes>" },
                { "version": 2, "encapsulated": "<base64>", "sealed": "<base64>", "secret": "<base64, 16 bytes>" } ] } ],
  "removed": ["7A41C0DE-…"]
}
```

- `kind` is 1 for a Mac (2 Windows, 3 Linux, 4 web, for later). Keys and sealed values are base64.
- `copiesHistory`, `true` on a device paired beside others, tells it to copy the history from them; left out otherwise. Receivers without seeding support ignore it.
- `revision` goes up by one with each change. The iPhone keeps it in the Keychain as well as in `devices.json`, so a reinstall doesn't start below what the Macs hold. A receiver applies a roster only if its revision is higher than the one it holds, so an old roster that a relay replays changes nothing.
- `keyVersion` is the key the iPhone seals with from this roster on.
- `keys`, for each device, is every dataset key version, each sealed with HPKE to that device's agreement key (the suite pairing uses, with info `"HealthPane key v1" ‖ deviceID ‖ datasetID ‖ version`). Every version, not only the newest: a device that joined after a rotation still needs the older keys to open envelopes sealed before it, which may still be on the relay or in the outbox. Each device can open only its own entries.
- `secret`, in a key, is the ID of the delivery secret from the device's pairing code ([pairing.md](pairing.md#the-delivery-secret)): the key is sealed with that secret as well as the agreement key (HPKE's pre-shared key mode), so breaking the agreement key alone doesn't open it. This matters most after a removal: the roster that carries the new key is sealed with the old one, which the removed device holds, so its agreement-key seal is all that stands between that device and the new key. Left out for a device paired with a code from before version 3, which kept no secret; its keys are sealed with the agreement key alone until it is paired again. A device that doesn't hold the secret a key names holds the roster's batch, as for any key it can't open.
- `kem`, in a key, is the ML-KEM ciphertext (base64, 1,120 bytes) whose secret is mixed into that delivery secret before the key is sealed ([pairing.md](pairing.md#ml-kem)). There when the iPhone kept the device's ML-KEM public key at pairing; left out otherwise. The iPhone checks the kept key against the hash in the device's code each time it makes the list.
- `removed` names every device that was forgotten.

What a receiver does with it:

- Adds the keys sealed to it to its keyring. Envelopes it was holding for an unknown key version open on the next receive ([sync-format.md](sync-format.md#receiving-on-the-mac): held envelopes are retried).
- Keeps the other devices' signing keys as **peers**, apart from the keyring's trusted producers. A peer's key checks a seed from that device and nothing else; a Mac never applies another receiver's envelopes as batches.
- Revokes on the relay every device in `removed` that is still registered there. Only a Mac's token can revoke devices on the relay, so this is how a device forgotten on the iPhone leaves the relay.
- If it finds itself in `removed`, it stops expecting anything new and says so: "Your iPhone removed this Mac on <date>. What arrived before then stays here." It keeps its data.

**One copy of the roster is sealed with each key version a device may still be on**, oldest first, each as its own batch. The roster is what hands a device the newer keys, so a device has to be able to open it with whichever key it holds: it opens the copy sealed with a key it has, which gives it the rest, and holds the other copies until then (they carry the same revision, so they change nothing). Sealing only with the key before a change relied on every earlier roster still waiting in the outbox for a device that was away. Starting over empties the outbox, and such a device could then open nothing ever again without being paired again.

The iPhone keeps the key each device has shown it holds (`keyVersion` in `devices.json`): the one its pairing carried, then the one its latest report is sealed with, which is the newest it has. A roster is sealed from the oldest of those on (`PairedDevices.rosterKeys`), so once every device has reported with the current key, a roster is sealed with that key alone. A device paired before this was kept counts as on any key until its first report, and a device restored to an earlier state says so in its next report.

**The iPhone queues a roster** whenever the devices or the key change, and again after it starts the sync over. What is owed is kept in `devices.json` (`owesNewKey`, `owesRoster`) and settled before every sync, so a change that failed, or that the app was stopped in the middle of, is made then. Starting over saves the roster as owed before it deletes the outbox, which may hold the only copy for a device that was away.

A removed device can read the copies sealed with keys it held, if it can still get them (from the relay until it is revoked there, or by watching the local network). That is the roster that removes it, and any sent before every remaining device has reported with the new key; later ones are sealed only with keys it never had. They tell it the names, IDs and public keys of the devices listed, and nothing it can use: every key inside is sealed to another device.

## Sending to several devices

The iPhone keeps one stream and one outbox. What changes is when an envelope may leave the outbox and how a flush walks the devices.

- **Leaving the outbox.** An envelope is deleted once every device's `delivered` is at or past its sequence.
- **A flush**, in sequence order, for each envelope:
  1. Sends it directly to each device that doesn't have it yet, unless that device failed earlier in this flush: to all of them at the same time, so devices that are away cost one wait between them, not one each. A valid receipt from that device moves its `delivered`.
  2. If devices that use the relay are still without it, pushes it to the relay once, which moves their `delivered` together: the relay holds it until each of them acknowledges.
  3. A device that fails directly and has no relay (or the relay failed too) is skipped for the rest of the flush, so nothing later overtakes what it is missing. The others carry on. Rule 5 of [sync-format.md](sync-format.md) ("one sender at a time, a failure stops the flush") now holds per device.
- **Unreachable devices cost time once.** As `FallbackTransport` does today, a device that didn't answer is skipped for a minute, so a flush of thousands of envelopes doesn't wait 15 seconds per envelope per absent Mac. That first wait is 4 seconds for a device the relay can take the envelope for ([direct-link.md](direct-link.md#timeouts)).

<a id="what-the-iphone-keeps"></a>**What the iPhone keeps.** A relay taking a batch isn't the device having it: the relay's retention period can run out, it can stop holding for a device that stayed away, be wiped, or be swapped for another before the device collects. So the iPhone keeps a copy of every batch a relay takes (`KeptBatches`, the `kept` folder), sealed as it was sent, until every device it was for lists it in its signed report. A device that then turns out to lack some is sent those same bytes again, alone: its place in the queue moves back to the first one (`DeviceFanout.sendAgain`), the others' don't move, and a batch a device already has changes nothing. This happens when a device's report says it missed history ([relay.md](relay.md#missed-history-and-resync)) and when a device is paired again with another relay, or none. The second is noted with the pairing, in `devices.json` (`relayChanged`), and settled at a later sync: when the device has vouched for everything the earlier relay took, or those batches are queued for it again, or, with a copy gone and the device's own report still not listing them, by sending everything. A device paired again without a relay vouches for them in the report it gives directly. At most 100 MB is kept, about three months of ordinary days; past that the oldest go, and a device lacking one of those is sent everything, as before.

**A device that is away, without a relay,** makes the outbox grow, because everything since its `delivered` waits for it. The device list shows it: "Waiting since May 3 · 120 MB kept on this iPhone". Forgetting it releases the space. There is no automatic limit: dropping data you haven't chosen to drop would be dishonest, and the relay is the answer for a device that is often away.

## Seeding a new device

A new device gets the history from a device that already has it, over the local network. The iPhone doesn't read Health again.

**Order is what makes it complete.** Everything the new device needs is in one of three places, and the steps run in this order so nothing falls between them:

1. The new device signs up with the relay (if it uses it). From now on the relay keeps everything it has until the new device acknowledges it too.
2. The iPhone adds it to the device list. From now on every envelope still in the outbox, and every new one, waits for it too.
3. The iPhone sends the roster. The new device learns from it that it copies the history and who its peers are. It moves its relay cursor to `floor` if it hasn't collected anything yet, then asks a peer for a seed.
4. The peer applies everything waiting in its inbox, then sends what its database holds.

**The peer applies what it has first, and waits for it.** Before the first page it lets a receive already running finish and runs one more, which must succeed; otherwise it sends no seed. Envelopes it had acknowledged on the relay but not yet applied are below the new device's `floor`, so the seed is the only way they reach it, and applied after the first page they could land behind pages already sent.

So anything the peer applied before step 4 is in the seed; anything after `floor` on the relay, or in the iPhone's outbox, reaches the new device by the ordinary routes. The two overlap, which the receiving rules make harmless: a sample arriving twice with the same version changes nothing. A gap would not be harmless, which is why the seed is cut last.

The new device starts its relay cursor at `floor` rather than at the beginning (`RelayInbound.startAtFloor`). A pull from the beginning would get `410 Gone` (the history before `floor` was deleted once every earlier device acknowledged it), which makes a Mac ask the iPhone for everything again. The Mac may already have pulled once, between pairing and the roster arriving, and asked: the iPhone treats a request made within a day of adding a device as answered (`VerifyLedger.newDeviceAdded`), since the copy brings that history. A later `410`, after the device has been away past the retention period, still asks, as now.

**The seed carries versions.** The receiving rules keep, for every sample ID, the version of the batch that last touched it, tombstones included ([sync-format.md](sync-format.md#receiving-rules)). A seed that re-sent samples as new batches would give them a new version, and an older deletion still on the relay would then lose to them and the sample would come back. So a seed is its own message: each sample travels with its original version, and each tombstone (a deleted sample, or one removed on the Mac) with its own. The new device applies each one only if it is newer than what it holds, sample by sample. Verify's own records (results, repair listings, the 30-day undo) aren't seeded; each device verifies for itself.

**The exchange**, on the direct link ([direct-link.md](direct-link.md#seeding-between-receivers)): the new device asks a peer for a page after a position (the last sample ID of the page before), signed with its own key; the peer checks the request against its roster and answers with one sealed page. The page names the request it answers, and the new device takes no other: a page recorded from an earlier copy, sent by something posing as the peer, could otherwise end the copy early.

**The new device trusts the peer for the history**, as it trusts the iPhone for what comes after. A peer's pages are applied like the iPhone's batches, so a paired device that has been taken over could give a new device wrong data, and it already holds all of the real data. Verify on the new device would show the difference, once it asks more than the first device. Only a page's samples and deletions are applied, never Verify's summaries or listings, and a version dated more than a day ahead counts as a day ahead ([sync-format.md](sync-format.md#version-order)). At most 2,000 samples and tombstones a page, fewer when that would pass 900 KB, so a history of millions of samples transfers as a few thousand pages over Wi-Fi. The new device commits each page, then saves where the next starts, so a seed that stops carries on (a page applied twice changes nothing).

**Which peer.** A device still copying doesn't serve anyone: it would hand over part of the history as all of it. The new device tries the other devices in its roster, the one it was copying from first, on the local network by Bonjour, until one answers. Positions are the peer's own, so changing peer starts from the beginning. It tries again at launch, when a roster arrives and after each receive. Seeding through the relay is for later, when the web client needs it (see [Later](#later)).

**When no peer answers.** The new device keeps trying, and says so in Settings › Devices: "Copying your history needs Mac mini on this Wi-Fi with HealthPane open." Meanwhile it already shows everything from the day it was paired. If you would rather not wait, the iPhone's Send everything again starts a new stream and every device gets everything (the others change nothing, at the cost of time and battery). It tries again every minute while the history is still needed: the other device may have been asleep, and nothing arrives on the new one when it wakes.

**The requester is checked twice.** A device serving the history checks the request against the roster when it arrives and again right before it seals the page (`SeedRequest.isAllowed`), with the roster and keys as they are then. Making the page waits on the inbox and the database, and a roster that forgets the requester can be applied meanwhile, with data sealed for those who remain.

## What "Synced" means

"Synced" means the data reached the device, never less.

Each device has one of these states on the iPhone:

| State | When |
| --- | --- |
| Synced | It confirmed everything the iPhone has sent: by receipts, or its signed report's `received` covers what the relay holds for it. And its seed, if it needed one, is done. |
| On the relay | The relay holds what it hasn't collected; nothing from it says it has it yet. |
| Getting your history | It is seeding. Its report says from which device and how far it has got. |
| Waiting | It hasn't got the latest, and there is no relay for it. Shows since when and how much the iPhone keeps for it. |

- **The headline** (the Sync tab's status, the Live Activity's last line) says "Synced" only when every device is Synced. Otherwise "Synced to 1 of 2 devices", and the device list says which and why.
- **Per device, from that device.** A receipt is signed by its device; a report is too and is checked against that device's key from its invitation. Nothing the relay says counts.
- **The seed's progress** comes in the device's report: an optional `seeding` key, `{"from": peerID, "done": 750000, "total": 2500000, "finished": false}`. It stays, with `finished: true`, once done, so an iPhone that missed the last report still learns it; it is left out by a device that copies nothing. The report format stays 2; older iPhones ignore it ([verify.md](verify.md)). The iPhone reads it from the relay for devices that use one, and straight from the device for the others, only while that device is copying.
- **Verify** should ask every device for its report and repair the union of what they found; a repair is ordinary batches, so it goes to every device. *Not built:* Verify asks the first device in the list only. Its ledger keeps one Mac's answers, and taking several needs its own change.

## Removing a device and rotating the key

Forget on the iPhone:

1. Takes the device out of the list and adds it to `removed`. Its place in the queue goes, so the outbox lets go of whatever was waiting only for it.
2. Saves the list as owing a new key and a roster (`owesNewKey`, `owesRoster`).
3. Makes the next dataset key version and keeps it in the Keychain beside the earlier ones (`dataset.key.<version>`, with the current version in `dataset.keyVersion`).
4. Queues a roster without the device, with the new key sealed to each remaining device, in a copy for each key they may hold.
5. Seals every later batch with the new key.

**Nothing is sealed while a new key is owed.** If step 3 fails, or the app is stopped before it, the iPhone says so and sends nothing new until the key has changed; it tries again before every sync. Continuing with the old key would let the forgotten device read newly sealed batches.

Envelopes already sealed stay as they are: the remaining devices hold the older key too. A remaining device that gets a new-key envelope before the roster holds it until the roster arrives.

What it protects, plainly:

- **The removed device can't read anything sent after removal**, even if it keeps pulling from the relay with its token: everything new is sealed with a key it never had. That is the point of rotating, and why removal rotates every time.
- **It keeps everything it already had.** The data on it, and every envelope sealed with a key it held, which includes what was on the relay before the removal. Rotation can't take back what a device already received. To delete that, remove HealthPane's data on that device itself.
- **It leaves the relay** when a remaining device that uses the relay applies the roster and revokes it. Until then it can still download sealed envelopes and, while registered, holds back their deletion; it can't open the new ones. Its token is a Mac's, so until then it can also remove or re-register the dataset's other devices there, which costs them the relay until they sign up again and never opens anything.
- **Revoking doesn't shut it out of the relay for good.** Every Mac that uses the relay was given the relay's setup token, and a forgotten Mac still has it, so it can sign up again. If you forget a device because you no longer control it, change the relay's setup token ([self-hosting.md](self-hosting.md)).
- **It may never be told.** A forgotten Mac says "Your iPhone removed this Mac" only if the roster that removes it reaches it. The iPhone no longer sends to it, so that happens only through the relay, before it is revoked there. Otherwise it just stops receiving; once the relay turns it away it says the iPhone may have removed it.
- **Forgetting the last device** has no one to send a roster to. The iPhone moves to a new key anyway, so the next device to pair gets only that, and the forgotten one stays registered on the relay until another Mac revokes it or the relay's database is cleared: the retention period deletes envelopes, not registrations. The next device starts the sync over, as the first device always does.

A forgotten Mac that is paired again later is a new device: it gets the current keys in the next roster and seeds again. The Mac knows it was forgotten from the roster, or, when that never reached it, because pairing brings a key newer than any it holds. It then drops the roster it had and how far it had copied, so it copies the whole history again, and signs up with the relay again, where its old token was revoked. A removal of it still waiting on another Mac is dropped when a roster lists it as a device again. A copy under way when the Mac is forgotten is stopped, and whatever it still had in flight can't write its progress back: a last page landing afterwards would otherwise mark the history copied. It drops the report it made for the earlier pairing, which may say that copy of the history finished, and the iPhone takes a report's word on copying only when it was made after the device was added (`PairedDevices.noteCopying`).

## Compatibility

- **Update every Mac before pairing a second device.** A Mac without this update holds the roster batches and applies everything else, so pairing a second device leaves it working; it doesn't learn about peers or seed anyone. After a removal it holds every batch sealed with the new key, until it updates.
- **An older iPhone** with an updated Mac sends to one Mac as now; the Mac never sees a roster and behaves as today.
- **Invitation version 4 and request version 3** (a signed code, and ML-KEM) are the formats now; a Mac takes no earlier request and an iPhone answers no earlier code. Whether ML-KEM is used is per pair of devices: both need a system that has it.
- **Invitation version 3 and request version 2** (the delivery secret) needed both apps updated: an updated iPhone doesn't answer an older Mac's code, and an updated Mac doesn't take an older iPhone's request. Devices already paired keep working as they were, with their keys sealed the earlier way.
- **Invitation version 2** is read by the new iPhone only. A new Mac shows a version 2 code; an iPhone without this update says it isn't a HealthPane code. Update the iPhone with the Mac, as for every format change so far.

## Later

- **Seeding through the relay**, for a device that never shares a network with another: a per-device mailbox on the relay for seed pages, sealed as on the direct link.
- **The web client** can pair the same way (a browser can make the keys and show a QR code), once pairing messages can go through a relay ([pairing.md](pairing.md#not-yet-covered)). Rather than seeding the whole history, it should fetch a period at a time.
- **Forward secrecy between rotations.** Rotation protects against a removed device, not against someone who copies the current key; that is still open ([security.md](security.md#not-covered-yet)).
