# Pairing an iPhone with a Mac

Pairing happens once per Mac, by scanning a QR code. The camera is the trusted channel: neither device ever trusts a key or an address that a network or server handed it.

The code is `HealthPaneSecurity/Pairing.swift`.

## Steps

1. **The Mac shows a QR code** (`PairingInvitation`). It holds the Mac's ID, its signing and agreement public keys, where to reach it, and a one-use 32-byte secret. The code expires after 5 minutes.
2. **The iPhone asks for the Mac's ML-KEM key,** when the code carries the hash of one and the iPhone's system has ML-KEM ([below](#ml-kem)). It takes only a key with that hash.
3. **The iPhone answers** (`PairingRequest`) with its own ID and signing public key, the dataset ID, and the dataset key sealed with HPKE to the Mac's agreement key and the code's secret together. The iPhone signs the request, then authenticates all of it with an HMAC keyed by the secret.
4. **The Mac checks the request** (`PairingSession.accept`): the code is unused and unexpired, the HMAC matches, the request names this Mac, the iPhone's signature is valid, and the dataset is the one this Mac already holds, if it still trusts an iPhone. For a dataset it holds, the request must also come with a key the Mac holds, or from an iPhone it trusts bringing a newer one, and it never replaces a key or a paired iPhone's signing key: a code can be seen or copied, and a dataset's ID is in every envelope's header, so the two alone mustn't let a stranger in. A Mac whose iPhones were all removed takes the new iPhone's dataset instead, or the same dataset under a key it didn't hold, after moving the old one's database and receiving state to a dated `HealthPane-previous-…` folder beside its data, so two datasets never mix. It stays there until you delete it in Settings › Storage (Earlier data). Then it unseals the dataset key, trusts the iPhone's signing key, keeps the code's delivery secret in its keyring for the keys sent later, and burns the code.
5. **The Mac answers** (`PairingConfirmation`) with a signature over the request. The iPhone checks it against the signing key it scanned, so it knows it reached the real Mac.

After that, the Mac can open the iPhone's envelopes. Any it received before pairing were held, and are applied on the next receive.

The iPhone keeps the invitation, including the Mac's signing key, but not its secret: that is zeroed in the saved copy (`PairingInvitation.withoutSecret`), and the delivery secret made from it is kept in the Keychain ([below](#the-delivery-secret)). It uses the signing key to check the Mac's signed receipt for every envelope it sends (see `docs/direct-link.md`).

When the code names a relay, the iPhone makes its own relay token for that relay (a new one for a relay it doesn't use yet, kept in its Keychain once the Mac confirms), and puts only the token's hash in the request. The Mac signs up with the relay using the setup token typed into its settings, then registers the iPhone's hash with its own relay token. So the setup token is typed once, on the Mac, and the iPhone's token never leaves it except to authenticate to the relay (see [relay.md](relay.md#tokens)).

When the iPhone pairs with a Mac it hasn't synced to before, it starts its sync state over (with several devices, only for the first one: a device paired beside others copies the history from them; see [devices.md](devices.md#seeding-a-new-device)): a new stream, empty anchors and an empty outbox. Its next sync sends everything in Health, so the new Mac gets the full history rather than only later changes.

A failed attempt leaves the code unused, so a typo or a stray request doesn't force a new code. An expired or used code needs a new one.

## How a code reaches the iPhone

The QR code holds a `healthpane://pair/…` link. Scanned or pasted inside the iPhone app, it pairs at once: that is an explicit action inside the app. The same link arriving from outside the app (tapped in a message or on a web page, scanned with the Camera app, opened by another app) only asks: "Pair with this Mac?", with Pair and Cancel, and nothing is sent until you agree. The question names the device the link is for and any host it gives as the Mac's address or as the relay. Anything can open such a link, and whoever made it chooses the keys, the expiry and the relay inside it, so pairing from one unasked would hand the dataset key and the whole Health history to a stranger's "Mac" on the same network and replace the real one. This is the only time the app asks: once paired, syncing never needs approval.

## What each part protects against

| Check | Stops |
| --- | --- |
| Keys come from the QR code | Someone on the network posing as the Mac |
| The Mac's signature on its code, checked before the iPhone seals anything | Whatever carried a link changing it on the way: taking out the hash of the Mac's ML-KEM key, or adding an address of its own |
| A code with a paired device's ID and another signing key is refused | A changed link putting other keys in a known device's place |
| HMAC with the one-use secret | Anyone who didn't scan this code pairing a device |
| A request for a dataset the Mac holds needs one of its keys, or a trusted iPhone | Someone who got a code and the dataset's ID joining it, to send the Mac their own device list and be handed its history |
| The iPhone's signature | A request claiming a phone's key without holding it |
| HPKE to the Mac's agreement key, bound to this Mac and dataset | Anyone else reading the dataset key, or replaying it into another pairing |
| ML-KEM mixed into the sealing as well, where both devices have it | Someone who also saw the code, from a link that traveled or a photo of the screen, opening the dataset key with a quantum computer ([below](#ml-kem)) |
| The code's secret sealed into that HPKE as well | Someone who records the request and later breaks the agreement key, as a quantum computer could, opening the dataset key ([below](#the-delivery-secret)) |
| The Mac's signed confirmation | The iPhone trusting the wrong Mac |
| Expiry and one use | An old photo of the code being used later |
| A link from outside the app waits for confirmation | A web page, message or other app pairing the iPhone with someone else's Mac |

## Message layouts

Integers are big-endian, UUIDs are 16 raw bytes, public keys are 33-byte compressed P-256 points, and `bytes16` is a 2-byte length followed by that many bytes.

**Invitation** (the QR code), about 250 to 330 bytes:

```
"HPPI"  version=4  macID  macSigningKey  macAgreementKey  secret(32)  expiresAt(UInt64 seconds)
endpointCount(UInt8)  endpoint: bytes16 (UTF-8)…
name: bytes16 (UTF-8, at most 64 bytes)  kind(UInt8: 1 Mac, 2 Windows, 3 Linux, 4 web)
kemKeyHash: bytes16   SHA-256 of the device's ML-KEM public key, or empty when its system has no ML-KEM
signature(64)         the device's P-256 signature, by macSigningKey, over everything before it
```

Format versions and validation:

- **Version 1** had no device name or kind (decodes as a Mac named `"Mac"`). **Version 2** added `name` and `kind` for multi-device lists ([devices.md](devices.md)). Because the code's creator chooses `name`, the iPhone trims it to 64 bytes and strips control characters, line breaks and bidirectional control characters as it parses the code; an empty result falls back to `"Mac"`.
- **Version 3** keeps the version 2 layout and signals that the receiver retains the code's delivery secret to open later key rotations. Stored invitations retain their original version so previously paired version 1/2 receivers keep receiving keys sealed to their agreement key until re-paired.
- **Version 4** adds `kemKeyHash` (empty before macOS 26) and `signature` over the preceding bytes. It is the only invitation version the iPhone pairs with; older versions fail with `"That code is from an older HealthPane"`, and any code with an all-zero secret (the format used for locally saved invitations) is rejected (`badCode`).

**Why the code is signed.** A code scanned from the Mac's screen arrives as the Mac made it. A link can be changed by whatever carried it, which has read the secret too. Without the hash of the ML-KEM key, the iPhone would pair without ML-KEM and send the dataset key sealed with that secret and the P-256 key alone; that the Mac then refuses the request is too late, the sealed key has left. The carrier can't sign as the Mac, so the iPhone checks the signature as it reads a scanned or pasted code (`init(link:)`) and again before it seals (`makeRequest`), over the bytes exactly as they arrived, and sends nothing for a code that fails. A code it saved itself has its secret zeroed and no longer matches its signature; those are never paired from. Two limits: a first pairing rests on the code, so a link replaced whole, signing key and all, is a device like any other as far as the iPhone can tell; and for a device already paired, a code with its ID and another signing key is refused (`PairedDevices.holdsAnotherKey`), since a device keeps its ID and keys together.

The first endpoint is the Mac's ID, its Bonjour name on the local network. An endpoint of the form `tcp://host:port` is an optional direct address ([direct-link.md](direct-link.md#reaching-the-mac-at-an-address)). An endpoint that is an `https://` (or `http://`) URL is the relay both devices use when they can't reach each other directly.

**Request:**

```
"HPPR"  version=3  macID  phoneID  phoneSigningKey  datasetID  keyVersion(UInt32)
encapsulatedKey: bytes16  sealedKey: bytes16
relayTokenHash: bytes16   the phone's RelayToken.hash as hex text, or empty when there is no relay
kemCiphertext: bytes16    the ML-KEM ciphertext, 1,120 bytes, or empty when ML-KEM isn't used
signature(64)   phone's P-256 signature over everything before it
hmac(32)        HMAC-SHA256 with the secret over everything before it
```

HPKE uses the `P256_SHA256_AES_GCM_256` suite in its pre-shared key mode (RFC 9180, `mode_psk`), with info `"HealthPane pairing v2" ‖ macID ‖ datasetID ‖ SHA-256(the code as scanned, without its signature)` and the delivery secret below as the pre-shared key. The code's hash, taken over the bytes as they were scanned and not as the fields would be written again (a name is cleaned as it is read, and a kind from a later HealthPane reads as a Mac), ties the request to the exact code the Mac showed. The iPhone has already refused a changed code by its signature; this is the Mac's own check of the same thing. Version 1 of the request used the base mode, the agreement key alone; a Mac no longer takes it. Version 3 added `kemCiphertext`, and is the only one taken now.

<a id="the-delivery-secret"></a>**The delivery secret** (`DeliverySecret`) is made from the code's 32-byte secret on both devices, and never sent:

```
key = HKDF-SHA256(secret, info: "HealthPane key delivery v1" ‖ macID, 32 bytes)       the pre-shared key
id  = HKDF-SHA256(secret, info: "HealthPane key delivery id v1" ‖ macID, 16 bytes)    the pre-shared key's ID
```

The agreement key is a P-256 key, and its public half is in the code, the request and the list of devices. A large enough quantum computer could work out the private half from it, and with that alone open every dataset key ever sealed to the device, from a recording made years earlier. The secret is 32 random bytes that only the camera carried, so a key sealed with both stays closed to someone who has the recording and the private key and never saw the code. The same secret seals every key the iPhone sends that device later ([devices.md](devices.md#the-device-list-the-iphone-sends-the-roster)); the device finds it by `id`, and keeps the secrets of earlier codes too, since the iPhone goes on using the code it last adopted when a later pairing's confirmation never reached it. What this doesn't cover is in [security.md](security.md#against-a-quantum-computer).

<a id="ml-kem"></a>**ML-KEM, where both devices have it.** The delivery secret holds only while nobody else saw the code. So a device whose system has it also makes an ML-KEM key (`KEMKey`: X-Wing, which is ML-KEM-768 joined with X25519), kept in its Keychain as `device.kem`. Its public half is 1,216 bytes, too many for a code that scans quickly, so the code carries its SHA-256 and the iPhone asks the device for the key over the direct link (`kemKeyRequest`), taking only a key with that hash. The device answers only while its code can still be used: not after it expires or has been used. The iPhone then makes a secret only the holder of that key can recover, and mixes it into the delivery secret before sealing:

```
(kemSecret, kemCiphertext) = X-Wing.Encapsulate(device's ML-KEM public key)
key' = HKDF-SHA256(kemSecret ‖ key, info: "HealthPane key delivery with ML-KEM v1" ‖ id ‖ kemCiphertext, 32 bytes)
```

`key'` takes the place of `key` as HPKE's pre-shared key, under the same `id`, and `kemCiphertext` travels beside the sealed key. So a dataset key is sealed three ways at once, and opening one that was recorded takes a break of P-256, and the code's secret, and a break of ML-KEM and X25519 together. Every key sent later is sealed the same way, each with a ciphertext of its own; the iPhone keeps the device's ML-KEM public key with the device for that, and the device keeps the delivery secret as the code made it.

The rules that keep this from being skipped:

- An iPhone that can use ML-KEM never pairs without it with a device whose code names a key (`missingKEMKey`). If the device doesn't answer with the key the code names, pairing fails; it doesn't fall back.
- Which layers are used is decided from the code, which the camera carried, and from what the iPhone's own system can do. Nothing on the network has a say.
- A Mac whose system has ML-KEM shows no code when it can't open its ML-KEM key, rather than one that leaves it out.
- An iPhone before iOS 26, or a device before macOS 26, has no ML-KEM. They pair with the delivery secret and the P-256 key, and the iPhone says so on the device's page ("Keys protected by").
- **Pairing a device again with stronger protection changes the dataset key** (`PairedDevices.add` sets `owesNewKey`, as forgetting a device does). The key in use reached that device the weaker way, where it may have been recorded; the new one reaches it the stronger way, so what is sent from then on has every layer the pair of devices can use. What was sent before stays as exposed as it was.

**Confirmation:**

```
"HPPC"  version=1  macID  phoneID  SHA-256(request)  signature(64) by the Mac
```

## Not yet covered

- Carrying these messages through a relay. The relays have no mailbox for them, so pairing still needs both devices on the same network. After pairing, the iPhone sends through the relay whenever it can't reach the Mac. The direct local-network route is in `docs/direct-link.md`.
- Pairing a new phone to an existing dataset, where the Mac hands the key to the phone.
- Seeding through the relay, for a device that never shares a network with another ([devices.md](devices.md#later)): a device added beside others copies the history over the local network only.
