# Sealed envelope format (version 1)

Every change batch leaves the iPhone inside a **sealed envelope**: encrypted so only paired Macs can read it, and signed so a Mac knows which iPhone sent it and that nothing was changed on the way.
Whatever carries envelopes (the direct link to a Mac, or a relay server) sees only the header below. It can store, order and pass envelopes along, but can't read or alter them.

The code is `HealthPaneSecurity/Envelope.swift`. A fixed example with all its keys is in [`Fixtures/envelope-v1.json`](../Fixtures/envelope-v1.json), for checking another implementation.

## Keys

| Key | Who has it | Used for |
| --- | --- | --- |
| Dataset key (32 random bytes, versioned) | The iPhone and every paired Mac | Encrypting batch contents with ChaCha20-Poly1305 |
| Device signing key (P-256) | Private: only its device. Public: every paired device | Signing envelopes |

The relay has neither.

## Layout

All integers are big-endian. UUIDs are their 16 raw bytes.

```
offset  size  field
     0     4  magic        "HPEN"
     4     1  version      1
     5     1  compression  0 = none
     6    16  datasetID    identifies the dataset
    22    16  streamID     the install that wrote it
    38     8  sequence     position in the stream (see sync-format.md)
    46    16  batchID      the batch's UUID
    62    16  producerID   the device that sealed it
    78     4  keyVersion   which dataset key encrypted it
    82    12  nonce        random, never reused with the same key
──────────── 94 bytes: the header
    94     4  length       ciphertext length in bytes, n
    98     n  ciphertext   encrypted batch JSON followed by the 16-byte Poly1305 tag
 98+n     64  signature    raw P-256 ECDSA signature (r ‖ s) over bytes 0 ..< 98+n
```

An envelope can be at most 1,000,000 bytes.

## Sealing (iPhone)

1. Encode the batch as JSON (see [sync-format.md](sync-format.md)).
2. Build the header with a fresh random nonce.
3. Encrypt with ChaCha20-Poly1305, using the header as additional authenticated data. This ties the contents to that exact header.
4. Sign header, length and ciphertext with the device's signing key.

Seal a batch once and keep the bytes. A retry resends the same envelope; it doesn't seal it again.

## Opening (Mac)

Check in this order and stop at the first failure:

1. The layout parses and `version` is 1. Read `version` before anything after it.
2. `datasetID` is this Mac's dataset.
3. `producerID` is a paired device that hasn't been removed.
4. The signature is valid for that device's public key.
5. This Mac has the dataset key for `keyVersion`.
6. The ciphertext decrypts and its tag checks out against the header.

Only then hand the batch to the receiving rules in sync-format.md.

## Reports from the Mac

Verify's report ([verify.md](verify.md)) is the one envelope a Mac seals: the same layout and keys, with the Mac as `producerID` and signer, the Mac's ID as `streamID`, the report's creation time in milliseconds as `sequence`, and a random `batchID`. Its plaintext is JSON with `"report": 2`. It also carries the Mac's word on what it has received and whether it missed history ([relay.md](relay.md#what-the-iphone-believes)). The iPhone opens it with a keyring that trusts only the paired Mac's key, so nothing else sealed with the dataset key reads as a report, and a Mac never trusts another Mac's envelopes as batches.

## What a relay checks

A relay can't verify signatures (it doesn't keep device keys) or decrypt anything. It should parse the header, reject anything that doesn't parse or is too large, and store envelopes by `datasetID`, `streamID` and `sequence`, ignoring a repeated `batchID`.

## Why it's built this way

- **Encryption above the transport.** The same envelope is safe whether it travels over the local network, a relay you host, or anything else.
- **The header is both signed and encrypted against.** A relay can't move an envelope to another stream or sequence, and even a paired device can't re-sign someone else's contents under a new header.
- **A fixed binary header** is quick to parse and has one way to encode it, so the bytes that are signed are always the bytes that are sent.
