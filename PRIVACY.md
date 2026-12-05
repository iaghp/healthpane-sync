# Privacy

HealthPane, as published in this repository, collects nothing. It reaches no server of its author's, and its author receives none of your data and can't see it. Anyone may change the code and publish their own build, so this describes this code, not every copy built from it.

## What the apps read

On the iPhone, the Health data you allow HealthPane to read, in the sheet iOS shows. That can include workout routes, which are a history of where you were, and medications, if you choose to share them. HealthPane never writes to Health.

The iPhone app also asks for the camera, to scan the pairing code (nothing is kept); for the local network, to reach your Mac; and for notifications, for one notice when a sync pauses.

## Where your data goes

Only to the devices you paired by scanning a code on their screen, sealed so that only they can open it. It goes straight to them over your local network or at an address you set, or through a relay when they're out of reach. A relay is a server you host yourself, or one run by someone you chose to trust; it only ever holds sealed envelopes it can't open ([security.md](docs/security.md)).

The apps take a relay's address over `https`. Plain `http` is accepted only for a relay on the same device or your local network, to try one out: there your Health data is still sealed, but the tokens that let your devices use the relay cross that network unprotected.

## What the apps don't have

- No account.
- No analytics, telemetry, advertising or tracking.
- No crash reporting of their own.
- No third-party code: the apps use Apple's frameworks and this repository's own package.

## Who else sees something

- **Apple, to wake the iPhone.** The iPhone keeps a small record and a subscription in your private iCloud database, the Mac writes the time of its request there, and Apple's push service delivers a silent push. None of it carries Health data. Apple's privacy policy covers both services.
- **Apple, for builds from TestFlight or the App Store.** Apple shares crash reports with the developer of a build: for a TestFlight build, along with usage data and the feedback you send, under TestFlight's terms; for an App Store build, only if you allow sharing with app developers in Settings › Privacy & Security › Analytics & Improvements.
- **A relay and whoever hosts it** see the envelopes' unencrypted headers (random IDs, sizes and times), each device's ID and the day it last connected, the phones' Apple push tokens, and, as any web server does, the addresses that connect. The relay itself records no addresses.
- **Any network your Mac or iPhone is on** can see that a HealthPane Mac is there, under a random ID that doesn't change; that the iPhone looks for it; and when and how much is sent, never what.
- **Anyone who can see your locked iPhone.** While a sync you started runs, the Lock Screen names the kind of data being read, such as "Reading Heart Rate".

## What is kept on your devices

- **On the Mac**, your Health data in a SQLite file, unencrypted so you and your own tools can read it. It is protected by your macOS account and by FileVault if it is on, while the file stays in the app's own folder on the startup disk ([mac-database.md](docs/mac-database.md)). The app's settings are kept beside it.
- **On the iPhone**, sealed batches waiting to be sent, and its bookkeeping: where it got to, the names of the apps and devices that wrote to Health, how many samples there are of each kind and from each source, and the dates they cover. No Health values.
- **On both**, a small diagnostics log of syncs. It names the kinds of data you record, with counts, sizes and times; never Health values, the names of medications or sources, locations, keys, tokens or addresses ([diagnostics.md](docs/diagnostics.md)). Treat an exported log as personal. It leaves the device only if you export it and share the file yourself, or in a backup, as below.

## Backups

- **iPhone.** A backup includes the sealed batches waiting to be sent, the copies kept of what a relay took, the list of paired devices, the bookkeeping above and the diagnostics log. The keys that open the batches are kept for this device only and can't be restored onto another device, so a backup on its own can't open them.
- **Mac.** A backup of your Mac, such as Time Machine, includes the database as it is on disk, unencrypted unless the backup itself is encrypted, and your login keychain, which holds the app's keys.

## Removing it

Forgetting a device on the iPhone moves to a new key that device doesn't have, so it can't read anything sent afterwards. It can still collect sealed envelopes from a relay until a remaining Mac removes it there.

Deleting an app doesn't delete everything:

- **iPhone.** Deleting the app deletes its files and settings. Its keys can stay in the iPhone's Keychain, as iOS keeps an app's Keychain items after the app is deleted.
- **Mac.** Moving HealthPane Receiver to the Trash leaves its data behind: the folder shown in Settings › Storage (inside `~/Library/Containers` unless you chose another one) and its keys in your login keychain, under the service `HealthPane Receiver`. Delete that folder, and the keys in Keychain Access, to remove them.
- **A relay** deletes envelopes once every paired Mac has collected them, or, once its retention period has passed, at the next upload. A device's registration and the iPhone's push token stay there until a Mac removes that device or the relay's host clears its database.
- **iCloud** keeps the wake record until you delete HealthPane's data from your iCloud storage.

## Questions and changes

For a question about privacy, open an issue in this repository; for a security problem, see [SECURITY.md](SECURITY.md). This file's history in the repository is the record of any change to it.
