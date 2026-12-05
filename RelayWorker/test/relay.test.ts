import { evictDurableObject, runInDurableObject } from "cloudflare:test";
import { env, exports } from "cloudflare:workers";
import { afterEach, expect, test, vi } from "vitest";
import { applePushKey, type ApplePushKey, type Relay } from "../src/index";

// The Swift relay's tests (Relay/Tests), against this one, so both answer the same. The cap is this relay's
// only, so its test is.

const setupToken = "test-setup-token-0123456789";
const day = 86_400_000;

afterEach(() => {
	vi.useRealTimers();
	vi.restoreAllMocks();
});

/** A dataset with a phone that seals envelopes, as the iPhone app would. Only the layout is real: the relay checks nothing else. */
class Fixture {
	datasetID = crypto.randomUUID().toUpperCase();
	streamID = crypto.randomUUID();
	phoneID = crypto.randomUUID().toUpperCase();
	phoneToken = crypto.randomUUID();
	macID = crypto.randomUUID().toUpperCase();
	macToken = crypto.randomUUID();

	get path() {
		return `/v1/datasets/${this.datasetID}`;
	}

	seal(text: string, sequence: number, batchID: string = crypto.randomUUID(), producer = this.phoneID): Uint8Array {
		const contents = new TextEncoder().encode(text);
		const ciphertextBytes = contents.length + 16;
		const envelope = new Uint8Array(94 + 4 + ciphertextBytes + 64);
		const view = new DataView(envelope.buffer);
		envelope.set(new TextEncoder().encode("HPEN"));
		envelope[4] = 1;
		envelope.set(uuidBytes(this.datasetID), 6);
		envelope.set(uuidBytes(this.streamID), 22);
		view.setBigUint64(38, BigInt(sequence));
		envelope.set(uuidBytes(batchID), 46);
		envelope.set(uuidBytes(producer), 62);
		view.setUint32(78, 1);
		// A fresh nonce and signature each time, so sealing the same batch again gives different bytes.
		crypto.getRandomValues(envelope.subarray(82, 94));
		view.setUint32(94, ciphertextBytes);
		envelope.set(contents, 98);
		crypto.getRandomValues(envelope.subarray(98 + ciphertextBytes));
		return envelope;
	}
}

function uuidBytes(id: string): Uint8Array {
	return Uint8Array.from(id.replaceAll("-", "").match(/../g)!, (pair) => parseInt(pair, 16));
}

async function hash(token: string): Promise<string> {
	const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
	return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

function call(path: string, method = "GET", token?: string, body?: BodyInit): Promise<Response> {
	return exports.default.fetch(`https://relay${path}`, { method, body, headers: token ? { authorization: `Bearer ${token}` } : {} });
}

async function register(f: Fixture, device: string, role: string, tokenHash: string, using: string): Promise<number> {
	return (await call(`${f.path}/devices`, "POST", using, JSON.stringify({ deviceID: device, role, tokenHash }))).status;
}

/** Registers the fixture's Mac with the setup token, then its phone with the Mac's token, as the apps do. */
async function registerPhoneAndMac(f: Fixture) {
	expect(await register(f, f.macID, "mac", await hash(f.macToken), setupToken)).toBe(204);
	expect(await register(f, f.phoneID, "phone", await hash(f.phoneToken), f.macToken)).toBe(204);
}

async function push(f: Fixture, envelope: Uint8Array, token = f.phoneToken): Promise<number> {
	return (await call(`${f.path}/envelopes`, "POST", token, envelope)).status;
}

async function pull(f: Fixture, after = 0, limit = 100, token = f.macToken) {
	const response = await call(`${f.path}/envelopes?after=${after}&limit=${limit}`, "GET", token);
	expect(response.status).toBe(200);
	const page = (await response.json()) as { envelopes: { position: number; data: string }[]; next: number; hasMore: boolean };
	return {
		positions: page.envelopes.map((entry) => entry.position),
		data: page.envelopes.map((entry) => Uint8Array.from(atob(entry.data), (character) => character.charCodeAt(0))),
		next: page.next,
		hasMore: page.hasMore,
	};
}

/** Pulls expecting `410 Gone`, and returns where the relay says to resume. */
async function pullExpectingGone(f: Fixture, after: number, token = f.macToken): Promise<number> {
	const response = await call(`${f.path}/envelopes?after=${after}`, "GET", token);
	expect(response.status).toBe(410);
	return ((await response.json()) as { resumeAfter: number }).resumeAfter;
}

async function status(f: Fixture) {
	const response = await call(f.path, "GET", f.macToken);
	expect(response.status).toBe(200);
	return (await response.json()) as { floor: number; latest: number; resyncRequested: boolean; acknowledged: number };
}

/** What the relay still holds: everything after its history floor. */
async function remaining(f: Fixture): Promise<number[]> {
	return (await pull(f, (await status(f)).floor)).positions;
}

async function ack(f: Fixture, position: number | string, token = f.macToken): Promise<number> {
	return (await call(`${f.path}/acks`, "POST", token, `{"position":${position}}`)).status;
}

function putPushToken(f: Fixture, token: string, using: string, environment = "production"): Promise<number> {
	return call(`${f.path}/push-token`, "PUT", using, JSON.stringify({ token, environment })).then((response) => response.status);
}

/** Moves the relay's clock, which is the system's. */
function advance(milliseconds: number) {
	vi.setSystemTime(Date.now() + milliseconds);
}

// MARK: Devices and tokens

test("health needs no token", async () => {
	expect(await (await call("/v1/health")).text()).toBe("ok");
});

test("refuses plain http, except on this computer", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const status = (origin: string) =>
		exports.default.fetch(`${origin}${f.path}`, { headers: { authorization: `Bearer ${f.macToken}` } }).then((response) => response.status);
	// A token sent over http:// is readable on the way, so the relay won't work at such an address.
	expect(await status("http://relay.example.com")).toBe(400);
	expect(await status("https://relay.example.com")).toBe(200);
	expect(await status("http://127.0.0.1:8787")).toBe(200);
	expect(await status("http://localhost:8787")).toBe(200);
});

test("the setup token only registers devices", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	// It can add a second Mac to a dataset that has devices, or give a Mac that lost its token a new one.
	expect(await register(f, crypto.randomUUID(), "mac", await hash("second-mac-token"), setupToken)).toBe(204);
	expect((await pull(f, 0, 100, "second-mac-token")).positions).toEqual([]);
	// But it is never a device token itself.
	expect(await push(f, f.seal("a", 1), setupToken)).toBe(401);
});

test("requests need a token from that dataset", async () => {
	const f = new Fixture(), other = new Fixture();
	await registerPhoneAndMac(f);
	await registerPhoneAndMac(other);
	const envelope = f.seal("a", 1);
	expect((await call(`${f.path}/envelopes`, "POST", undefined, envelope)).status).toBe(401);
	expect(await push(f, envelope, "wrong")).toBe(401);
	expect(await push(f, envelope, other.phoneToken)).toBe(401);
	expect(await push(f, envelope)).toBe(201);
});

test("a dataset nobody registered keeps nothing and lets nobody in", async () => {
	const f = new Fixture();
	expect(await push(f, f.seal("a", 1))).toBe(401);
	expect((await call(f.path, "GET", f.macToken)).status).toBe(401);
	expect(await register(f, f.macID, "mac", await hash(f.macToken), "not the setup token")).toBe(401);
	// Strangers trying IDs mustn't make the relay store something for each one.
	const tables = await runInDurableObject(env.RELAY.get(env.RELAY.idFromName(f.datasetID)), (_: Relay, state) =>
		state.storage.sql.exec("SELECT COUNT(*) AS count FROM sqlite_master").one().count,
	);
	expect(tables).toBe(0);
	expect((await call("/v1/datasets/not-an-id", "GET", f.macToken)).status).toBe(400);
});

// An iPhone's token only sends. One that leaks mustn't be able to replace the Mac's token, make itself a Mac
// (and acknowledge what the real Mac hasn't collected), or remove the Mac.
// A setup token short enough to guess lets no one in, as the Swift relay refuses to start with one.
test("a short setup token registers nothing", async () => {
	const f = new Fixture();
	const give = (token: string) => runInDurableObject(env.RELAY.get(env.RELAY.idFromName(f.datasetID)), (relay: Relay) => {
		const settings = relay as unknown as { env: Env };
		settings.env = { ...settings.env, SETUP_TOKEN: token };
	});
	await give("short");
	expect(await register(f, f.macID, "mac", await hash(f.macToken), "short")).toBe(401);
	await give("sixteen-or-more-characters");
	expect(await register(f, f.macID, "mac", await hash(f.macToken), "sixteen-or-more-characters")).toBe(204);
});

test("only a Mac or the setup token manages devices", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const stolen = await hash("attacker");
	expect(await register(f, f.macID, "mac", stolen, f.phoneToken)).toBe(403);
	expect(await register(f, f.phoneID, "mac", stolen, f.phoneToken)).toBe(403);
	expect(await register(f, crypto.randomUUID(), "mac", stolen, f.phoneToken)).toBe(403);
	expect((await call(`${f.path}/devices/${f.macID}`, "DELETE", f.phoneToken)).status).toBe(403);
	// The Mac still has its token and its role, and the phone is still only a phone.
	expect((await pull(f)).positions).toEqual([]);
	expect(await ack(f, 0, f.phoneToken)).toBe(403);
});

test("revoked devices are locked out", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	expect((await call(`${f.path}/devices/${f.phoneID}`, "DELETE", f.macToken)).status).toBe(204);
	expect(await push(f, f.seal("a", 1))).toBe(401);
	// Revoking it again also succeeds, so a Mac that retries is told it's done.
	expect((await call(`${f.path}/devices/${f.phoneID.toLowerCase()}`, "DELETE", f.macToken)).status).toBe(204);
});

test("rejects malformed registrations", async () => {
	const f = new Fixture();
	expect(await register(f, crypto.randomUUID(), "phone", f.phoneToken, setupToken)).toBe(400);
	expect(await register(f, crypto.randomUUID(), "watch", await hash("x"), setupToken)).toBe(400);
	expect(await register(f, "not-an-id", "mac", await hash("x"), setupToken)).toBe(400);
	expect((await call(`${f.path}/devices`, "POST", setupToken, "not json")).status).toBe(400);
});

// MARK: Envelopes

test("repeat pushes are harmless but conflicting bytes are refused", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const batchID = crypto.randomUUID();
	const envelope = f.seal("steps", 1, batchID);
	expect(await push(f, envelope)).toBe(201);
	expect(await push(f, envelope)).toBe(200);
	// Same batch ID sealed again gives different bytes (fresh nonce): that's a bug or tampering.
	expect(await push(f, f.seal("steps", 1, batchID))).toBe(409);
	expect((await pull(f)).data).toEqual([envelope]);
});

// The relay has no key to tell which of two copies of a batch the iPhone signed. Someone with a token for the dataset
// who saw an envelope could upload a copy under another signature first; refusing the second would keep the iPhone's
// own out. Both are kept, and a Mac skips the one that doesn't verify.
test("the same batch under another signature is kept beside the first", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const envelope = f.seal("steps", 1);
	const copy = envelope.slice();
	copy[copy.length - 1] ^= 1;
	expect(await push(f, copy, f.macToken)).toBe(201);
	expect(await push(f, envelope)).toBe(201);
	expect(await push(f, envelope)).toBe(200);
	expect(await push(f, copy)).toBe(200);
	expect((await pull(f)).data).toEqual([copy, envelope]);
});

// Asking from a later position sends nothing, and must not count as having been sent what lies before it: a Mac
// could then acknowledge, and the relay delete, envelopes that Mac never got.
test("asking from a later position does not let a Mac acknowledge what it was not sent", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	for (const sequence of [1, 2]) await push(f, f.seal("batch", sequence));
	expect((await pull(f, 2)).data).toEqual([]);
	expect(await ack(f, 2)).toBe(400);
	expect((await pull(f)).data).toHaveLength(2);
	expect(await ack(f, 2)).toBe(204);
});

test("refuses anything that is not an envelope for this dataset", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	expect(await push(f, new TextEncoder().encode("hello"))).toBe(400);
	expect(await push(f, f.seal("a", 1).slice(0, -1))).toBe(400);
	const extra = new Uint8Array([...f.seal("a", 1), 0]);
	expect(await push(f, extra)).toBe(400);
	const newerVersion = f.seal("a", 1);
	newerVersion[4] = 2;
	expect(await push(f, newerVersion)).toBe(400);
	expect(await push(f, new Fixture().seal("a", 1))).toBe(400);
	expect(await push(f, new Uint8Array(1_000_001))).toBe(413);
	// The same when the upload doesn't say how long it is: refused as it passes the limit, not after reading it all.
	const stream = new ReadableStream<Uint8Array>({
		start(controller) {
			for (let sent = 0; sent < 11; sent += 1) controller.enqueue(new Uint8Array(100_000));
			controller.close();
		},
	});
	expect(await push(f, stream as unknown as Uint8Array)).toBe(413);
	expect((await pull(f)).positions).toEqual([]);
});

test("pulls page in arrival order", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	// Arrival order, not sequence order: the Mac's own rules handle sequence.
	const envelopes = [3, 1, 2, 4, 5].map((sequence) => f.seal(`batch ${sequence}`, sequence));
	for (const envelope of envelopes) await push(f, envelope);

	const first = await pull(f, 0, 2);
	expect(first.data).toEqual(envelopes.slice(0, 2));
	expect(first.hasMore).toBe(true);
	const second = await pull(f, first.next, 2);
	expect(second.data).toEqual(envelopes.slice(2, 4));
	const third = await pull(f, second.next, 2);
	expect(third.data).toEqual([envelopes[4]]);
	expect(third.hasMore).toBe(false);
	const empty = await pull(f, third.next);
	expect(empty.data).toEqual([]);
	expect(empty.next).toBe(third.next);
});

test("pulls stop at the byte budget", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const envelopes = [1, 2, 3, 4].map((sequence) => f.seal("x".repeat(1000), sequence));
	for (const envelope of envelopes) await push(f, envelope);
	const size = envelopes[0].length;
	const page = (after: number, byteBudget: number) =>
		runInDurableObject(env.RELAY.get(env.RELAY.idFromName(f.datasetID)), (relay: Relay) => relay.page(after, 100, byteBudget));

	const two = await page(0, size * 2 + 10);
	expect(two.envelopes.map((envelope) => envelope.data)).toEqual(envelopes.slice(0, 2));
	expect(two.hasMore).toBe(true);
	// A single envelope bigger than the budget is still returned, so a pull always makes progress.
	const tiny = await page(two.envelopes[1].position, 1);
	expect(tiny.envelopes.map((envelope) => envelope.data)).toEqual([envelopes[2]]);
	expect(tiny.hasMore).toBe(true);
	const rest = await page(tiny.envelopes[0].position, 8_000_000);
	expect(rest.envelopes.map((envelope) => envelope.data)).toEqual([envelopes[3]]);
	expect(rest.hasMore).toBe(false);
});

test("an envelope of the largest size comes back whole", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const largest = f.seal("x".repeat(1_000_000 - 94 - 4 - 16 - 64), 1);
	expect(largest.length).toBe(1_000_000);
	expect(await push(f, largest)).toBe(201);
	expect((await pull(f)).data).toEqual([largest]);
});

test("datasets are kept apart", async () => {
	const f = new Fixture(), other = new Fixture();
	await registerPhoneAndMac(f);
	await registerPhoneAndMac(other);
	await push(other, other.seal("theirs", 1));
	const mine = f.seal("mine", 1);
	await push(f, mine);
	expect((await pull(f)).data).toEqual([mine]);
});

// The cap is this relay's own. At the cap an upload is refused, and the iPhone keeps
// what was refused, so nothing is lost and no gap is made.
test("a full dataset refuses new envelopes until a Mac collects", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const big = () => f.seal("x".repeat(800_000), 1);
	const first = big();
	expect(await push(f, first)).toBe(201);
	expect(await push(f, big())).toBe(507);
	// A repeat of what is already stored is still answered as stored.
	expect(await push(f, first)).toBe(200);
	// Another dataset has its own room.
	const other = new Fixture();
	await registerPhoneAndMac(other);
	expect(await push(other, other.seal("x".repeat(800_000), 1))).toBe(201);

	const collected = await pull(f);
	expect(await ack(f, collected.next)).toBe(204);
	expect(await push(f, big())).toBe(201);
});

// When active Macs are caught up and send no new acknowledgments, the next upload triggers pruning
// of envelopes held only by an absent Mac.
test("a full dataset makes room once the Mac it was held for has been away too long", async () => {
	vi.useFakeTimers({ toFake: ["Date"] });
	const f = new Fixture();
	await registerPhoneAndMac(f);
	expect(await register(f, crypto.randomUUID(), "mac", await hash(crypto.randomUUID()), f.macToken)).toBe(204);
	const big = (sequence: number) => f.seal("x".repeat(800_000), sequence);
	expect(await push(f, big(1))).toBe(201);
	const collected = await pull(f);
	expect(await ack(f, collected.next)).toBe(204);
	expect(await push(f, big(2)), "still held for the other Mac").toBe(507);

	// The Mac in use keeps asking, finds nothing new, and so acknowledges nothing.
	advance(15 * day);
	expect((await pull(f, collected.next)).positions).toEqual([]);
	expect(await push(f, big(3))).toBe(201);
	expect((await pull(f, collected.next)).positions.length).toBe(1);
});

// A request that reads a body waits for it, and others run meanwhile. Who is asking is looked up again once the
// body is in, so a device removed in between gets nothing done.
function slowBody(data: Uint8Array): { body: ReadableStream<Uint8Array>; finish: () => void } {
	let finish = () => {};
	const body = new ReadableStream<Uint8Array>({
		start(controller) {
			controller.enqueue(data.subarray(0, 1));
			finish = () => {
				controller.enqueue(data.subarray(1));
				controller.close();
			};
		},
	});
	return { body, finish: () => finish() };
}
const aMoment = () => new Promise((resolve) => setTimeout(resolve, 50));

test("a device removed while its upload is on the way stores nothing", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const slow = slowBody(f.seal("late", 1));
	const upload = push(f, slow.body as unknown as Uint8Array);
	await aMoment();
	expect((await call(`${f.path}/devices/${f.phoneID}`, "DELETE", f.macToken)).status).toBe(204);
	slow.finish();
	expect(await upload).toBe(401);
	expect((await pull(f)).positions).toEqual([]);
});

test("a Mac removed while it registers a device registers nothing", async () => {
	const f = new Fixture();
	const otherToken = crypto.randomUUID(), sneakedIn = crypto.randomUUID();
	await registerPhoneAndMac(f);
	expect(await register(f, crypto.randomUUID(), "mac", await hash(otherToken), setupToken)).toBe(204);
	// The Mac being removed tries to put itself back under a new token.
	const registration = JSON.stringify({ deviceID: crypto.randomUUID(), role: "mac", tokenHash: await hash(sneakedIn) });
	const slow = slowBody(new TextEncoder().encode(registration));
	const request = call(`${f.path}/devices`, "POST", f.macToken, slow.body);
	await aMoment();
	expect((await call(`${f.path}/devices/${f.macID}`, "DELETE", otherToken)).status).toBe(204);
	slow.finish();
	expect((await request).status).toBe(401);
	expect((await call(f.path, "GET", sneakedIn)).status).toBe(401);
});

// MARK: Acks and clean-up

test("deletes envelopes once every Mac has applied them", async () => {
	const f = new Fixture();
	const secondMac = crypto.randomUUID(), secondToken = crypto.randomUUID();
	await registerPhoneAndMac(f);
	expect(await register(f, secondMac, "mac", await hash(secondToken), f.macToken)).toBe(204);
	for (const sequence of [1, 2, 3]) await push(f, f.seal(`b${sequence}`, sequence));
	const all = await pull(f);
	await pull(f, 0, 100, secondToken);

	expect(await ack(f, all.positions[1])).toBe(204);
	expect(await remaining(f), "the second Mac hasn't applied them yet").toEqual(all.positions);

	expect(await ack(f, all.positions[0], secondToken)).toBe(204);
	expect(await remaining(f)).toEqual(all.positions.slice(1));

	// Removing the second Mac stops it holding envelopes back.
	await call(`${f.path}/devices/${secondMac}`, "DELETE", f.macToken);
	expect(await remaining(f)).toEqual([all.positions[2]]);

	// An older ack never moves a Mac backwards.
	expect(await ack(f, all.positions[0])).toBe(204);
	expect(await remaining(f)).toEqual([all.positions[2]]);
});

// A Mac inactive for more than two weeks stops pinning envelopes for active Macs; if it later reconnects,
// it receives 410 Gone and recovers via resync.
test("a Mac away for long stops holding envelopes back", async () => {
	vi.useFakeTimers({ toFake: ["Date"] });
	const f = new Fixture();
	const awayToken = crypto.randomUUID();
	await registerPhoneAndMac(f);
	expect(await register(f, crypto.randomUUID(), "mac", await hash(awayToken), f.macToken)).toBe(204);
	await push(f, f.seal("one", 1));
	const first = await pull(f);
	expect(await ack(f, first.next)).toBe(204);
	expect(await remaining(f), "kept for the Mac that hasn't collected").toEqual(first.positions);

	// Thirteen days on, it is still kept.
	advance(13 * day);
	await push(f, f.seal("two", 2));
	const second = await pull(f, first.next);
	expect(await ack(f, second.next)).toBe(204);
	expect((await remaining(f)).length).toBe(2);

	// After fourteen without a word from it, what the Mac in use has applied goes.
	advance(2 * day);
	await push(f, f.seal("three", 3));
	const third = await pull(f, second.next);
	expect(await ack(f, third.next)).toBe(204);
	expect(await remaining(f)).toEqual([]);

	// Back again, it is told it missed history, and from then on envelopes are kept for it as before.
	expect(await pullExpectingGone(f, 0, awayToken)).toBe(third.next);
	await push(f, f.seal("four", 4));
	const fourth = await pull(f, third.next);
	expect(await ack(f, fourth.next)).toBe(204);
	expect(await remaining(f)).toEqual(fourth.positions);
});

// Existing datasets upgraded to add `seen_at` treat previously registered devices as active at migration time
// so their uncollected envelopes are not immediately pruned.
test("devices from before they were timed count as seen at the update", async () => {
	vi.useFakeTimers({ toFake: ["Date"] });
	const f = new Fixture();
	const earlierToken = crypto.randomUUID();
	await registerPhoneAndMac(f);
	expect(await register(f, crypto.randomUUID(), "mac", await hash(earlierToken), f.macToken)).toBe(204);
	const object = env.RELAY.get(env.RELAY.idFromName(f.datasetID));
	await runInDurableObject(object, (_: Relay, state) => {
		state.storage.sql.exec("ALTER TABLE devices DROP COLUMN seen_at");
	});
	advance(30 * day);
	// A new instance of the object, as after a deploy, finds the table without the column.
	await evictDurableObject(object);

	await push(f, f.seal("one", 1));
	const page = await pull(f);
	expect(await ack(f, page.next)).toBe(204);
	expect(await remaining(f), "still kept for the Mac from before the update").toEqual(page.positions);
});

test("only a Mac acknowledges", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	expect(await ack(f, 1, f.phoneToken)).toBe(403);
});

test("keeps envelopes until every Mac has acked", async () => {
	const f = new Fixture();
	// Only the phone so far: nothing is deleted, so a Mac paired later still gets everything.
	expect(await register(f, f.phoneID, "phone", await hash(f.phoneToken), setupToken)).toBe(204);
	const envelope = f.seal("early", 1);
	await push(f, envelope);
	expect(await register(f, f.macID, "mac", await hash(f.macToken), setupToken)).toBe(204);
	expect((await pull(f)).data).toEqual([envelope]);
});

test("deletes envelopes past the retention period", async () => {
	vi.useFakeTimers({ toFake: ["Date"] });
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const old = f.seal("old", 1);
	await push(f, old);
	advance(29 * day);
	const recent = f.seal("recent", 2);
	await push(f, recent);
	expect((await pull(f)).data).toEqual([old, recent]);

	advance(2 * day);
	await push(f, f.seal("new", 3));
	// A Mac that hadn't read `old` is told it missed history, and where to carry on from.
	const resumeAfter = await pullExpectingGone(f, 0);
	expect((await pull(f, resumeAfter)).data[0]).toEqual(recent);
});

// MARK: Missed history

test("a Mac added after pruning is told it missed history", async () => {
	const f = new Fixture();
	const lateToken = crypto.randomUUID();
	await registerPhoneAndMac(f);
	await push(f, f.seal("one", 1));
	const first = await pull(f);
	expect(await ack(f, first.next)).toBe(204);

	expect(await register(f, crypto.randomUUID(), "mac", await hash(lateToken), setupToken)).toBe(204);
	expect(await pullExpectingGone(f, 0, lateToken)).toBe(first.next);
	// The first Mac, which did apply it, carries on as normal.
	expect((await pull(f, first.next)).positions).toEqual([]);
});

test("a cursor ahead of the relay is told to reset", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	await push(f, f.seal("one", 1));
	// A cursor from another relay, or from before this one was wiped.
	expect(await pullExpectingGone(f, 1000)).toBe(0);
});

test("a Mac can only acknowledge what it was sent", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	await push(f, f.seal("one", 1));
	await push(f, f.seal("two", 2));
	expect(await ack(f, 1), "nothing sent yet").toBe(400);

	const first = await pull(f, 0, 1);
	expect(await ack(f, first.next + 1)).toBe(400);
	expect(await ack(f, "9223372036854775807")).toBe(400);
	expect(await ack(f, '"1"')).toBe(400);
	expect(await ack(f, first.next)).toBe(204);
	expect((await remaining(f)).length, "the second envelope is kept").toBe(1);
});

test("expired history reports a reset instead of a successful catch-up", async () => {
	vi.useFakeTimers({ toFake: ["Date"] });
	const f = new Fixture();
	await registerPhoneAndMac(f);
	await push(f, f.seal("first", 1));
	const first = await pull(f);
	await ack(f, first.next);
	await push(f, f.seal("unseen second", 2));
	advance(31 * day);
	await push(f, f.seal("third", 3));
	await pullExpectingGone(f, first.next);
});

// An envelope the Mac never collected, then deleted by the retention period, moves `floor` up.
// `acknowledged` must not move, or the phone would think its data reached the Mac.
test("expiry does not count as the Mac acknowledging", async () => {
	vi.useFakeTimers({ toFake: ["Date"] });
	const f = new Fixture();
	await registerPhoneAndMac(f);
	await push(f, f.seal("unseen", 1));
	advance(31 * day);
	await push(f, f.seal("pruning trigger", 2));
	const after = await status(f);
	expect(after.floor).toBeGreaterThanOrEqual(1);
	expect(after.acknowledged).toBe(0);
});

test("a Mac can ask the phone to resync", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	expect((await status(f)).resyncRequested).toBe(false);
	expect((await call(`${f.path}/resync`, "POST", f.macToken)).status).toBe(204);
	expect((await status(f)).resyncRequested).toBe(true);
	expect((await call(`${f.path}/resync`, "DELETE", f.phoneToken)).status).toBe(204);
	expect((await status(f)).resyncRequested).toBe(false);
});

// MARK: Verify reports

test("a Mac leaves a report and the phone collects it", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	expect((await call(`${f.path}/report/${f.macID}`, "GET", f.phoneToken)).status).toBe(404);

	const report = f.seal("report", 1, crypto.randomUUID(), f.macID);
	expect((await call(`${f.path}/report`, "PUT", f.phoneToken, report)).status).toBe(403);
	// Not one the phone sealed, nor another dataset's, nor anything that isn't an envelope.
	expect((await call(`${f.path}/report`, "PUT", f.macToken, f.seal("report", 1))).status).toBe(400);
	expect((await call(`${f.path}/report`, "PUT", f.macToken, new Fixture().seal("report", 1))).status).toBe(400);
	expect((await call(`${f.path}/report`, "PUT", f.macToken, "hello")).status).toBe(400);
	expect((await call(`${f.path}/report`, "PUT", f.macToken, new Uint8Array(256 * 1024 + 1))).status).toBe(413);

	expect((await call(`${f.path}/report`, "PUT", f.macToken, report)).status).toBe(204);
	const newer = f.seal("newer report", 2, crypto.randomUUID(), f.macID);
	expect((await call(`${f.path}/report`, "PUT", f.macToken, newer)).status).toBe(204);
	const collected = await call(`${f.path}/report/${f.macID}`, "GET", f.phoneToken);
	expect(new Uint8Array(await collected.arrayBuffer())).toEqual(newer);

	// Removing the Mac removes its report. Another Mac does it, as when the iPhone forgets a device.
	const otherToken = crypto.randomUUID();
	expect(await register(f, crypto.randomUUID(), "mac", await hash(otherToken), setupToken)).toBe(204);
	expect((await call(`${f.path}/devices/${f.macID}`, "DELETE", otherToken)).status).toBe(204);
	expect((await call(`${f.path}/report/${f.macID}`, "GET", f.phoneToken)).status).toBe(404);
});

// MARK: Push tokens and waking

test("only a phone registers a push token, and a relay without a push key can't wake", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const pushToken = "ab".repeat(32);
	expect(await putPushToken(f, pushToken, f.macToken)).toBe(403);
	expect(await putPushToken(f, pushToken, setupToken)).toBe(401);
	// Saved, ready for when the relay is given a push key.
	expect(await putPushToken(f, pushToken, f.phoneToken)).toBe(204);
	expect(await putPushToken(f, "cd".repeat(32), f.phoneToken, "development")).toBe(204);

	// The token goes into the path of the request to Apple.
	for (const token of ["", "abc", pushToken.toUpperCase(), "../../3/device/ab", "ab".repeat(201)]) {
		expect(await putPushToken(f, token, f.phoneToken)).toBe(400);
	}
	expect(await putPushToken(f, pushToken, f.phoneToken, "staging")).toBe(400);

	expect((await call(`${f.path}/wake`, "POST", f.phoneToken)).status).toBe(403);
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(501);
});

/** Gives the fixture's relay an Apple push key made here, and returns the public half to check its tokens with. */
async function givePushKey(f: Fixture): Promise<CryptoKey> {
	const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
	const der = new Uint8Array((await crypto.subtle.exportKey("pkcs8", pair.privateKey)) as ArrayBuffer);
	const lines = btoa(String.fromCharCode(...der)).match(/.{1,64}/g)!.join("\n");
	const key: ApplePushKey = {
		key: `-----BEGIN PRIVATE KEY-----\n${lines}\n-----END PRIVATE KEY-----\n`,
		keyID: "KEY1234567",
		teamID: "TEAM123456",
		topic: "com.example.HealthPane",
	};
	await runInDurableObject(env.RELAY.get(env.RELAY.idFromName(f.datasetID)), (relay: Relay) => {
		relay.applePush = key;
	});
	return pair.publicKey;
}

/** Stands in for Apple: records each push and answers as `answer` says. Nothing here reaches the network. */
function standInForApple(answer: () => Response | Promise<Response> = () => new Response(null, { status: 200 })) {
	const pushes: { url: string; headers: Headers; body: string }[] = [];
	vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
		pushes.push({ url: String(input), headers: new Headers(init?.headers), body: String(init?.body) });
		return answer();
	});
	return pushes;
}

function fromBase64URL(text: string): Uint8Array {
	return Uint8Array.from(atob(text.replaceAll("-", "+").replaceAll("_", "/")), (character) => character.charCodeAt(0));
}

test("a Mac wakes the phone with a silent push Apple can check, at most once a minute", async () => {
	vi.useFakeTimers({ toFake: ["Date"] });
	const f = new Fixture();
	await registerPhoneAndMac(f);
	const publicKey = await givePushKey(f);
	const pushes = standInForApple();

	// No phone has registered yet.
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(409);
	expect(pushes).toHaveLength(0);

	expect(await putPushToken(f, "ab".repeat(32), f.phoneToken, "development")).toBe(204);
	expect((await call(`${f.path}/wake`, "POST", f.phoneToken)).status).toBe(403);
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(204);
	expect(pushes).toHaveLength(1);
	const push = pushes[0];
	expect(push.url).toBe(`https://api.sandbox.push.apple.com/3/device/${"ab".repeat(32)}`);
	expect(push.headers.get("apns-push-type")).toBe("background");
	expect(push.headers.get("apns-priority")).toBe("5");
	expect(push.headers.get("apns-topic")).toBe("com.example.HealthPane");
	expect(Number(push.headers.get("apns-expiration"))).toBe(Math.floor(Date.now() / 1000) + 300);
	// It says only "sync now".
	expect(JSON.parse(push.body)).toEqual({ aps: { "content-available": 1 }, healthpane: { source: "relay", sentAt: Math.floor(Date.now() / 1000) } });

	// The provider token is the JWT Apple documents, signed by the relay's key.
	const authorization = push.headers.get("authorization")!;
	expect(authorization.startsWith("bearer ")).toBe(true);
	const [header, claims, signature] = authorization.slice(7).split(".");
	expect(JSON.parse(new TextDecoder().decode(fromBase64URL(header)))).toEqual({ alg: "ES256", kid: "KEY1234567" });
	expect(JSON.parse(new TextDecoder().decode(fromBase64URL(claims)))).toEqual({ iss: "TEAM123456", iat: Math.floor(Date.now() / 1000) });
	expect(
		await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey, fromBase64URL(signature), new TextEncoder().encode(`${header}.${claims}`)),
	).toBe(true);

	// Again within the minute: refused, and nothing sent.
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(429);
	expect(pushes).toHaveLength(1);

	// Ten minutes on, when a Mac next asks: woken again with the provider token kept in the database, since Apple
	// throttles a relay that makes a new one more than every 20 minutes. A production token goes to the
	// production server.
	expect(await putPushToken(f, "cd".repeat(32), f.phoneToken)).toBe(204);
	advance(10 * 60_000);
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(204);
	expect(pushes).toHaveLength(2);
	expect(pushes[1].url).toBe(`https://api.push.apple.com/3/device/${"cd".repeat(32)}`);
	expect(pushes[1].headers.get("authorization")).toBe(authorization);

	// Past 50 minutes a new one is signed, well inside the hour Apple accepts one for.
	advance(41 * 60_000);
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(204);
	const later = pushes[2].headers.get("authorization")!;
	expect(later).not.toBe(authorization);
	const [laterHeader, laterClaims, laterSignature] = later.slice(7).split(".");
	expect(JSON.parse(new TextDecoder().decode(fromBase64URL(laterClaims))).iat).toBe(Math.floor(Date.now() / 1000));
	expect(
		await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey, fromBase64URL(laterSignature), new TextEncoder().encode(`${laterHeader}.${laterClaims}`)),
	).toBe(true);
});

// Two Mac apps on one Mac come to the front together and both ask.
test("two wakes at once send one push and sign one token", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	await givePushKey(f);
	expect(await putPushToken(f, "ab".repeat(32), f.phoneToken)).toBe(204);
	const pushes = standInForApple();
	const sign = vi.spyOn(crypto.subtle, "sign");
	const answers = await Promise.all([call(`${f.path}/wake`, "POST", f.macToken), call(`${f.path}/wake`, "POST", f.macToken)]);
	expect(answers.map((answer) => answer.status).sort()).toEqual([204, 429]);
	expect(pushes).toHaveLength(1);
	expect(sign).toHaveBeenCalledTimes(1);
});

test("a push key put right is used at once, and a token Apple no longer takes is dropped", async () => {
	vi.useFakeTimers({ toFake: ["Date"] });
	const f = new Fixture();
	await registerPhoneAndMac(f);
	await givePushKey(f);
	expect(await putPushToken(f, "ab".repeat(32), f.phoneToken)).toBe(204);
	let answer = () => new Response(null, { status: 200 });
	const pushes = standInForApple(() => answer());
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(204);

	// The operator replaces the key file and keeps the key ID and team: the token kept from the first key isn't used.
	const corrected = await givePushKey(f);
	advance(61_000);
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(204);
	const [header, claims, signature] = pushes[1].headers.get("authorization")!.slice(7).split(".");
	expect(
		await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, corrected, fromBase64URL(signature), new TextEncoder().encode(`${header}.${claims}`)),
	).toBe(true);

	// Apple says there were too many new tokens: the kept one stays, since a new one is what it objects to.
	advance(61_000);
	answer = () => Response.json({ reason: "TooManyProviderTokenUpdates" }, { status: 429 });
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
	answer = () => new Response(null, { status: 200 });
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(204);
	expect(pushes[3].headers.get("authorization")).toBe(pushes[1].headers.get("authorization"));

	// Apple no longer takes the kept token: the next wake signs another.
	advance(61_000);
	answer = () => Response.json({ reason: "ExpiredProviderToken" }, { status: 403 });
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
	answer = () => new Response(null, { status: 200 });
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(204);
	expect(pushes[5].headers.get("authorization")).not.toBe(pushes[4].headers.get("authorization"));
});

test("only a token Apple calls dead is forgotten, and one registered meanwhile is kept", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	await givePushKey(f);
	expect(await putPushToken(f, "ab".repeat(32), f.phoneToken)).toBe(204);

	// The relay's topic is wrong, which says nothing about the phone's token.
	let answer: () => Response | Promise<Response> = () => Response.json({ reason: "DeviceTokenNotForTopic" }, { status: 400 });
	const pushes = standInForApple(() => answer());
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
	expect(pushes).toHaveLength(2);

	// Not a token for this server.
	answer = () => Response.json({ reason: "BadDeviceToken" }, { status: 400 });
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(409);

	// The phone registers a new token while Apple is still answering about the old one: only the old one goes.
	expect(await putPushToken(f, "ab".repeat(32), f.phoneToken)).toBe(204);
	answer = async () => {
		expect(await putPushToken(f, "ef".repeat(32), f.phoneToken)).toBe(204);
		return Response.json({ reason: "Unregistered" }, { status: 410 });
	};
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
	answer = () => new Response(null, { status: 200 });
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(204);
	expect(pushes.at(-1)!.url).toBe(`https://api.push.apple.com/3/device/${"ef".repeat(32)}`);
});

// `echo … | wrangler secret put APNS_TOPIC` leaves a line break on the end.
test("the push key's values are trimmed, and all four are needed", () => {
	const set = { APNS_KEY: "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n", APNS_KEY_ID: "KEY1234567\n", APNS_TEAM_ID: " TEAM123456", APNS_TOPIC: "com.example.HealthPane\r\n" };
	expect(applePushKey(set)).toEqual({ key: set.APNS_KEY.trim(), keyID: "KEY1234567", teamID: "TEAM123456", topic: "com.example.HealthPane" });
	expect(applePushKey({ ...set, APNS_TOPIC: " \n" })).toBeUndefined();
	expect(applePushKey({ ...set, APNS_KEY_ID: undefined })).toBeUndefined();
	expect(applePushKey({})).toBeUndefined();
});

test("a wake Apple turns down isn't counted, and a dead token is forgotten", async () => {
	vi.useFakeTimers({ toFake: ["Date"] });
	const f = new Fixture();
	await registerPhoneAndMac(f);
	await givePushKey(f);
	expect(await putPushToken(f, "ab".repeat(32), f.phoneToken)).toBe(204);

	// The relay's own key or topic is wrong: the token stays, and the next wake isn't held back.
	let answer = () => Response.json({ reason: "InvalidProviderToken" }, { status: 403 });
	const pushes = standInForApple(() => answer());
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
	expect(pushes).toHaveLength(2);

	// The app was deleted: the token will never work again, so the relay forgets it.
	answer = () => Response.json({ reason: "Unregistered" }, { status: 410 });
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(409);
	expect(pushes).toHaveLength(3);

	// Apple can't be reached at all.
	expect(await putPushToken(f, "ab".repeat(32), f.phoneToken)).toBe(204);
	vi.spyOn(globalThis, "fetch").mockRejectedValue(new Error("unreachable"));
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(502);
});

test("a push key that isn't one leaves the relay unable to wake", async () => {
	const f = new Fixture();
	await registerPhoneAndMac(f);
	await runInDurableObject(env.RELAY.get(env.RELAY.idFromName(f.datasetID)), (relay: Relay) => {
		relay.applePush = { key: "not a key", keyID: "K", teamID: "T", topic: "com.example.HealthPane" };
	});
	expect(await putPushToken(f, "ab".repeat(32), f.phoneToken)).toBe(204);
	const pushes = standInForApple();
	expect((await call(`${f.path}/wake`, "POST", f.macToken)).status).toBe(501);
	expect(pushes).toHaveLength(0);
});
