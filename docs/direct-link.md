# Direct link: iPhone straight to the Mac

When the iPhone can reach the Mac, on the same network or at an address the Mac gave it, the iPhone sends its sealed envelopes straight to the Mac. The code is `HealthPaneSync/DirectLink.swift`, `Wire.swift` and `Ingress.swift`.

## Finding the Mac

The Mac advertises a Bonjour service of type `_healthpane._tcp` named after its device ID, the same ID that is in the pairing QR code. The iPhone connects to that service name, so it finds the Mac whatever its IP address is today.

Both apps need the Local Network permission. The Mac app also needs the network server entitlement.

## Reaching the Mac at an address

Bonjour only works on the same network. For anywhere else, the Mac can be given an address in Settings › Devices: the host name or IP address the iPhone reaches it at, such as its name on a Tailscale network or any other VPN. HealthPane doesn't set that network up or talk to it; it only connects to the address.

- **The Mac listens on port 47474** (`DirectAddress.defaultPort`; HealthPane Receiver on 47475, so both apps can be open on one Mac and each keep its address) so the address stays good across restarts. If something else has the port, it listens on any port and is found by Bonjour only; Settings says so, and no address goes into a pairing code.
- **The address travels in the pairing code** as one more endpoint, `tcp://host:port` ([pairing.md](pairing.md)). Changing it means pairing again. Only a plain host and port are taken: letters, digits, dots, hyphens and, for IPv6, colons. A colon is taken only in a whole IPv6 address, so a name typed with its port (`mac.local:47474`) is refused rather than put into the code as a host nothing can find.
- **The iPhone tries both at once**, the Bonjour service and the address, and uses whichever connects first (`DirectClient`). Pairing goes the same way, so it no longer needs the same Wi-Fi once the Mac has an address.
- **What connects first may say nothing.** Something listening at a stale address can take the connection and never reply. With another way to try, the first to connect gets half of the time that is left, and the rest is kept for the others.
- **Connecting first doesn't make it the Mac.** A saved address can go stale: the Mac lost port 47474 after a restart and is found by Bonjour only, and something else answers at the address. So when the exchange with the first to connect fails, or its reply isn't the Mac's (a receipt or pairing confirmation its key signed, or a report), the iPhone tries the other way, giving it 3 seconds to connect. If neither gives an answer that counts, the first reply there was is used, so a refusal the Mac really sent is still shown.
- **An address is where to connect, never who answers.** The network behind it is trusted no more than a café's Wi-Fi: whatever answers, only a receipt or report signed by the Mac key from the pairing code counts, and only envelopes signed by a paired iPhone are stored. A device that shares the VPN can connect to the port and gets no further than one on the local network would.

It replaces "the same Wi-Fi", not the relay: both devices still have to be on at the same time.

## Messages

One request and one reply per TCP connection. Each message is one frame: a type byte, a 4-byte big-endian body length, then the body. Bodies over 2 MB are refused.

| Type | Name | Direction | Body |
| --- | --- | --- | --- |
| 1 | `pairRequest` | iPhone → Mac | an encoded `PairingRequest` |
| 2 | `pairConfirmation` | Mac → iPhone | an encoded `PairingConfirmation` |
| 3 | `envelope` | iPhone → Mac | one encoded sealed envelope |
| 4 | `accepted` | Mac → iPhone | a 64-byte delivery receipt |
| 5 | `failed` | Mac → iPhone | a short UTF-8 reason, for the log |
| 6 | `reportRequest` | iPhone → Mac | `"HPRR"  version=1  requesterID  deviceID  issuedAt(UInt64 seconds)  signature(64)`, signed by the iPhone over everything before it (`ReportRequest`): asks the device named for its latest Verify report |
| 7 | `report` | Mac → iPhone | the report, a sealed envelope the Mac signed, or empty when there is none ([verify.md](verify.md)) |
| 10 | `kemKeyRequest` | iPhone → Mac | empty: asks for the Mac's ML-KEM public key, before pairing with a code that carries its hash ([pairing.md](pairing.md#ml-kem)) |
| 11 | `kemKey` | Mac → iPhone | the key, 1,216 bytes |

## Seeding between receivers

A device added beside others copies the history from one of them over this link: the new device connects to the other's Bonjour service, as the iPhone does, with two more frames.

| Type | Name | Direction | Body |
| --- | --- | --- | --- |
| 8 | `seedRequest` | new device → peer | `"HPSQ"  version=1  requesterID  peerID  datasetID  after(16, the page before's last sample ID, all zero for the first)  issuedAt(UInt64 seconds)  signature(64)`, signed by the new device over everything before it (`SeedRequest`) |
| 9 | `seedPage` | peer → new device | one sealed envelope by the peer, holding a seed page ([sync-format.md](sync-format.md#seed-pages)) |

- The peer answers only a request from a device in the iPhone's latest roster that it holds, not removed, for its own dataset, signed with that device's key from the roster, and issued within the last 5 minutes. Anything else gets `failed` with the one fixed refusal.
- The page envelope has the peer as `producerID` and signer, the peer's ID as `streamID`, the time in milliseconds as `sequence`, and the newest dataset key the peer has. The new device opens it with a keyring that trusts only that peer's key, from the roster, so a seed can never read as a batch, nor a batch as a seed.
- The page says which request it answers: `answers`, the SHA-256 of the request's bytes, inside the sealed page. The new device takes a page only as the answer to the request it just sent. The link is plain TCP and the peer is found by an unauthenticated Bonjour name, so anything on the network can answer in its place with a page it recorded before; the last page of an earlier copy would end this one with most of the history missing.
- The peer answers each request once: one recorded and sent again within its five minutes is refused, since the first page of a large history costs a count of every row.
- Before the first page the peer applies everything waiting in its inbox, so the seed has all it received before it was cut ([devices.md](devices.md#seeding-a-new-device)).
- One page per connection, as for every other exchange here. The new device commits each page, then saves its `next`, before asking for the next.
- The new device finds the peer by Bonjour only, under the peer's ID: the roster carries no address, so seeding needs both on the same network.

## Why plain TCP is enough

The connection itself isn't encrypted or authenticated. Each message protects itself instead:

- **Pairing** is authenticated by the scanned QR code (see `docs/pairing.md`).
- **Envelopes** are encrypted and signed by the iPhone. Before storing one, the Mac checks that it is for its dataset, from a paired iPhone, and that the signature is valid. Anything else is refused and not stored, so a forged copy can't take a batch ID ahead of the real one.
- **Receipts** are signed by the Mac. The iPhone deletes an envelope from its outbox only after checking the receipt against the Mac signing key it scanned when pairing. Something else on the network answering "accepted" can't make a valid receipt, so it can't trick the iPhone into dropping data. The envelope stays queued and goes out on the next sync.

Someone on the network can see that a HealthPane iPhone is talking to a HealthPane Mac, along with the envelope headers (dataset, stream, sequence and batch IDs) and sizes. Health data stays encrypted. Over a VPN such as Tailscale the connection is encrypted again, so only the two devices see even the headers.

## What a stranger gets

Anything that can reach the port can connect, so the Mac gives it as little as it can:

- **Its ML-KEM public key only while a pairing code can be used.** The key is public, but it tells this Mac apart from every other, so once the code has expired or been used, and outside pairing, a `kemKeyRequest` gets the refusal a pairing request would.
- **Its report only to a paired iPhone.** The report is sealed, but its header names the dataset, and making it costs the Mac work. A `reportRequest` must be signed by an iPhone this Mac is paired with, name this Mac, and be less than five minutes old. Anything else gets the refusal an envelope from a stranger gets.
- **One reason for every refusal.** Until an envelope checks out as a paired iPhone's, the reply is only "This Mac didn't accept that" (`EnvelopeIngress.refusal`), not whether the dataset, the device or the signature was wrong. A pairing request that fails its checks is told to show a new code, not which check failed.
- **16 connections at once** (`DirectServer.maxConnections`). Each may hold a message of up to 2 MB for 30 seconds, so past the limit a new connection is dropped at once. An iPhone sends one message per connection, one at a time, and sends a dropped one again on its next sync.

An older Mac that doesn't support frames 6 and 7 drops the connection, which the iPhone treats as no report. An iPhone app from before requests were signed sends an empty one, which a current Mac refuses, so both are updated together. The iPhone takes as the Mac's answer only a report signed by the Mac key it scanned, or none at all; after anything else it looks for the report the Mac left on the relay.

## Delivery receipt

The Mac signs, with its P-256 signing key (raw 64-byte ECDSA signature):

```
"HealthPane receipt v1"   21 bytes, UTF-8
macID                     16 bytes
SHA-256(envelope)         32 bytes, over the envelope's exact encoded bytes
```

A receipt covers one exact envelope. The Mac only signs after the envelope is safely stored, so even an old receipt replayed for the same bytes proves the Mac stored them.

## Timeouts

A request for the Verify report gets 3 seconds while a sync waits on it: the report can wait for the next sync. A Mac that was just sent data makes its report again before answering, a second or two with millions of samples, so the iPhone's question of which devices are online is asked apart from the sync, once it has ended, and gives each device 10 seconds (`DirectTransport.reportTimeout`). When the time runs out, the ways not yet tried are not started: a connection cancelled before it starts never reports a state. The iPhone gives any other whole exchange (connecting, sending and reading the reply) 15 seconds, then gives up and reports the Mac as unreachable. When a relay can take the envelope for that device, it waits only 4 seconds for the Mac to connect (`DirectTransport.connectTimeoutBesideRelay`): a Mac that isn't there never says so, and iOS gives a background wake about 30 seconds in all. Once connected, the exchange keeps its 15 seconds. A Mac that misses the 4 gets the envelope from the relay. Canceling the sync stops it at once. The Mac drops a connection that hasn't finished after 30 seconds.
