import { DurableObject } from "cloudflare:workers";

// The HealthPane relay on Cloudflare Workers: the same API as the Swift relay in `Relay/`, described in
// docs/relay.md. It stores and forwards sealed envelopes. It checks that each one parses and belongs to
// the dataset in the URL, but it can't open them: it never has a dataset key or a device's signing key.
// Each dataset is kept by its own Durable Object, with its own small SQLite database, so one dataset's
// requests run one at a time and nothing in one can reach another.

const maxEnvelopeBytes = 1_000_000;
/** A Verify report lists at most 200 differences, about 40 KB sealed. */
const maxReportBytes = 256 * 1024;
/** How many bytes at the end of an envelope are its signature: the rest is what the signature covers. */
const signatureBytes = 64;
/** A setup token shorter than this lets no one in: it could be guessed. The Swift relay refuses to start with one. */
const minSetupTokenLength = 16;
const defaultPageSize = 100;
const maxPageSize = 500;
const pageByteBudget = 8_000_000;
/** Apple says not to assume a push token's size. Today's are 32 bytes; this leaves plenty of room. */
const maxPushTokenBytes = 200;
/**
 * Rate limit for waking a dataset's phones (once per minute) to protect battery and avoid APNs throttling.
 */
const wakeIntervalSeconds = 60;
/** A wake that arrives later than this is no use, so Apple may drop it after. */
const pushExpirySeconds = 5 * 60;
/**
 * Apple rejects a provider token older than an hour, and throttles a provider that makes new ones more than every
 * 20 minutes (`TooManyProviderTokenUpdates`), so each is reused for 50 minutes.
 */
const providerTokenSeconds = 50 * 60;

const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const hexHashPattern = /^[0-9a-f]{64}$/;

/** An answer other than success, with the message the apps show or log. */
class Refusal extends Error {
	constructor(readonly status: number, message: string) {
		super(message);
	}
}

type Role = "phone" | "mac";
type Device = { id: string; role: Role };
type Credentials = { hash: string; isSetupToken: boolean };
/** The Apple push key: the `.p8` file's contents, its key ID, the team's ID, and the iPhone app's bundle ID. */
export type ApplePushKey = { key: string; keyID: string; teamID: string; topic: string };

export default {
	async fetch(request, env): Promise<Response> {
		const url = new URL(request.url);
		// Cloudflare also answers at http://, where a device's relay token would cross the network in the clear.
		// Refused, not redirected: by then the token has been sent, and a refusal shows the wrong address at once.
		// A relay being tried on this computer (`wrangler dev`) has no HTTPS.
		if (url.protocol === "http:" && !["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)) {
			return refuse(new Refusal(400, "Use https:// for this relay."));
		}
		const parts = url.pathname.split("/").filter(Boolean);
		if (parts[0] === "v1" && parts[1] === "health" && parts.length === 2 && request.method === "GET") {
			return new Response("ok");
		}
		if (parts[0] === "v1" && parts[1] === "datasets" && parts.length >= 3) {
			if (!uuidPattern.test(parts[2])) return refuse(new Refusal(400, `Not a valid ID: ${parts[2]}`));
			// Named in the uppercase form the apps use, so any spelling of an ID reaches the same object.
			return env.RELAY.get(env.RELAY.idFromName(parts[2].toUpperCase())).fetch(request);
		}
		return refuse(new Refusal(404, "Not found."));
	},
} satisfies ExportedHandler<Env>;

/** One dataset's devices, envelopes and reports. */
export class Relay extends DurableObject<Env> {
	private sql = this.ctx.storage.sql;
	private hasTables = false;
	/**
	 * The relay's Apple push key, when all four `APNS_*` values are set: the topic comes from the operator, never
	 * from a phone. Without it `wake` answers 501. Not private, so a test can give the relay a key of its own.
	 */
	applePush = applePushKey(this.env);

	async fetch(request: Request): Promise<Response> {
		try {
			const parts = new URL(request.url).pathname.split("/").filter(Boolean);
			return await this.dataset(request, parts[2].toUpperCase(), parts.slice(3));
		} catch (error) {
			if (error instanceof Refusal) return refuse(error);
			throw error;
		}
	}

	// MARK: Requests for a dataset

	private async dataset(request: Request, dataset: string, path: string[]): Promise<Response> {
		const route = `${request.method} ${path[0] ?? ""}`;
		const one = path.length <= 1;
		// Re-check credentials after every async body read because concurrent requests can revoke or rotate
		// the caller's token before the write executes.
		const who = await this.credentials(request);

		// Phone tokens are rejected so a compromised phone cannot replace a Mac token or forge acknowledgments.
		if (route === "POST devices" && one) {
			const allowed = () => {
				if (this.authorize(who, true)?.role === "phone") throw new Refusal(403, "Only a Mac, or the setup token, registers devices.");
			};
			allowed();
			const body = await json(request);
			allowed();
			if (typeof body.deviceID !== "string" || !uuidPattern.test(body.deviceID) || (body.role !== "phone" && body.role !== "mac")) {
				throw new Refusal(400, "A registration needs a deviceID, a role of phone or mac, and a tokenHash.");
			}
			if (typeof body.tokenHash !== "string" || !hexHashPattern.test(body.tokenHash)) {
				throw new Refusal(400, "tokenHash must be 64 lowercase hex characters.");
			}
			// The first thing stored for a dataset, so only someone with the setup token makes this object keep anything.
			this.createTables();
			this.sql.exec(
				`INSERT INTO devices (device, role, token_hash, seen_at) VALUES (?, ?, ?, ?)
				 ON CONFLICT (device) DO UPDATE SET role = excluded.role, token_hash = excluded.token_hash, seen_at = excluded.seen_at`,
				body.deviceID.toUpperCase(), body.role, body.tokenHash, now(),
			);
			return noContent();
		}

		let device = this.authorize(who)!;
		const onlyMac = (what: string) => {
			if (device.role !== "mac") throw new Refusal(403, what);
		};
		/** The request's body, and the sender looked up again once it is in. */
		const read = async <T>(body: Promise<T>): Promise<T> => {
			const value = await body;
			device = this.authorize(who)!;
			return value;
		};

		if (route === "POST envelopes" && one) {
			const data = await read(bytes(request, maxEnvelopeBytes));
			const header = envelopeHeader(data);
			if (!header) throw new Refusal(400, "Not a valid HealthPane envelope.");
			if (header.dataset !== dataset) throw new Refusal(400, "The envelope belongs to another dataset.");
			// Worked out before anything is looked up: hashing waits, and other requests run meanwhile.
			const digest = await read(sha256Hex(data));
			this.deleteExpired();
			let key = header.batch;
			let stored = this.sql.exec("SELECT position, data FROM envelopes WHERE batch = ?", key).toArray()[0];
			if (stored && !same(new Uint8Array(stored.data as ArrayBuffer), data)) {
				const kept = new Uint8Array(stored.data as ArrayBuffer);
				if (!same(kept.subarray(0, -signatureBytes), data.subarray(0, -signatureBytes))) {
					throw new Refusal(409, "This batch ID is already stored with different contents.");
				}
				// The same batch under another signature. The relay has no key to tell which copy the iPhone signed, and
				// whoever uploads first would otherwise keep the iPhone's own copy out. So both are kept: a Mac skips the
				// one that doesn't verify, and applying a batch twice changes nothing.
				key = `${header.batch}:${digest}`;
				stored = this.sql.exec("SELECT position, data FROM envelopes WHERE batch = ?", key).toArray()[0];
			}
			if (stored) return reply({ position: stored.position }, 200);
			// Prune envelopes held only by Macs past the absence threshold before checking the storage cap,
			// since active Macs that are already caught up will not send new acknowledgments.
			this.pruneAcknowledged();
			// Refused, not dropped: the iPhone keeps a refused envelope and sends it again, so a full relay
			// loses nothing and leaves no gap for a Mac to find.
			const held = this.sql.exec("SELECT held FROM history").one().held as number;
			if (held + data.length > Number(this.env.MAX_DATASET_BYTES)) {
				throw new Refusal(507, "This relay is holding all it keeps for one dataset. Open HealthPane on your Mac to collect it.");
			}
			const position = this.sql.exec(
				"INSERT INTO envelopes (batch, data, received_at) VALUES (?, ?, ?) RETURNING position", key, data, now(),
			).one().position;
			return reply({ position }, 201);
		}

		// 410 when the reader can't catch up from that position: envelopes after it were deleted (expired, or
		// pruned before this Mac was added), or it is ahead of anything stored here (it came from another relay).
		if (route === "GET envelopes" && one) {
			const query = new URL(request.url).searchParams;
			const after = integer(query.get("after")) ?? 0;
			const limit = Math.min(Math.max(integer(query.get("limit")) ?? defaultPageSize, 1), maxPageSize);
			const page = this.page(after, limit, pageByteBudget);
			// Checked after reading the page, as the Swift relay does: nothing is deleted between the two here.
			const { floor, latest } = this.status();
			if (after < floor || after > latest) return reply({ resumeAfter: floor }, 410);
			const last = page.envelopes.at(-1)?.position;
			const next = last ?? after;
			// Only up to what was sent: asking from a later position sends nothing, and must not let this Mac
			// acknowledge, and so delete, what it was never given.
			if (last !== undefined) this.sql.exec("UPDATE devices SET served = MAX(served, ?) WHERE device = ?", last, device.id);
			return reply({
				envelopes: page.envelopes.map((envelope) => ({ position: envelope.position, data: base64(envelope.data) })),
				next,
				hasMore: page.hasMore,
			}, 200);
		}

		// Positions beyond `served` are rejected so a bad cursor cannot delete undelivered envelopes.
		if (route === "POST acks" && one) {
			onlyMac("Only a Mac acknowledges envelopes.");
			const position = (await read(json(request))).position;
			onlyMac("Only a Mac acknowledges envelopes.");
			if (typeof position !== "number" || !Number.isSafeInteger(position)) throw new Refusal(400, "An acknowledgement needs a position.");
			const updated = this.sql.exec(
				"UPDATE devices SET acked = MAX(acked, ?) WHERE device = ? AND served >= ? RETURNING acked", position, device.id, position,
			).toArray();
			if (updated.length === 0) throw new Refusal(400, "That position is beyond what this relay has sent this Mac.");
			this.pruneAcknowledged();
			return noContent();
		}

		if (route === "GET " && path.length === 0) return reply(this.status(), 200);

		// Legacy resync flag; current clients rely on the Mac's signed report instead.
		if ((route === "POST resync" || route === "DELETE resync") && one) {
			this.sql.exec("UPDATE history SET resync_requested = ?", request.method === "POST" ? 1 : 0);
			return noContent();
		}

		// The relay can't open it; it only checks that it is an envelope of this dataset, from this Mac.
		if (route === "PUT report" && one) {
			onlyMac("Only a Mac leaves a report.");
			const data = await read(bytes(request, maxReportBytes));
			onlyMac("Only a Mac leaves a report.");
			const header = envelopeHeader(data);
			if (header?.dataset !== dataset || header.producer !== device.id) {
				throw new Refusal(400, "Not a HealthPane envelope from this Mac for this dataset.");
			}
			this.sql.exec("INSERT INTO reports (device, data) VALUES (?, ?) ON CONFLICT (device) DO UPDATE SET data = excluded.data", device.id, data);
			return noContent();
		}

		if (route === "GET report" && path.length === 2) {
			const report = this.sql.exec("SELECT data FROM reports WHERE device = ?", uuid(path[1])).toArray()[0];
			if (!report) throw new Refusal(404, "No report from that Mac.");
			return new Response(report.data as ArrayBuffer, { headers: { "content-type": "application/octet-stream" } });
		}

		if (route === "DELETE devices" && path.length === 2) {
			onlyMac("Only a Mac removes devices.");
			const removed = uuid(path[1]);
			for (const table of ["devices", "push_tokens", "reports"]) this.sql.exec(`DELETE FROM ${table} WHERE device = ?`, removed);
			this.pruneAcknowledged();
			return noContent();
		}

		// Saved even without a push key, so waking works as soon as the operator adds one.
		if (route === "PUT push-token" && one) {
			if (device.role !== "phone") throw new Refusal(403, "Only a phone registers a push token.");
			const body = await read(json(request));
			if (device.role !== "phone") throw new Refusal(403, "Only a phone registers a push token.");
			// The token goes into the path of the request to Apple, so it must be plain hex.
			if (typeof body.token !== "string" || !/^([0-9a-f]{2})+$/.test(body.token) || body.token.length > 2 * maxPushTokenBytes) {
				throw new Refusal(400, "token must be the push token in lowercase hex.");
			}
			if (body.environment !== "development" && body.environment !== "production") {
				throw new Refusal(400, "environment must be development or production.");
			}
			// One statement that saves nothing for a phone removed while this request was being read.
			const saved = this.sql.exec(
				`INSERT INTO push_tokens (device, token, environment)
				 SELECT ?, ?, ? WHERE EXISTS (SELECT 1 FROM devices WHERE device = ? AND role = 'phone')
				 ON CONFLICT (device) DO UPDATE SET token = excluded.token, environment = excluded.environment
				 RETURNING device`,
				device.id, body.token, body.environment, device.id,
			).toArray();
			if (saved.length === 0) throw new Refusal(401, "This device was removed.");
			return noContent();
		}

		if (route === "POST wake" && one) {
			onlyMac("Only a Mac wakes the phone.");
			return this.wake();
		}

		throw new Refusal(404, "Not found.");
	}

	/**
	 * Sends each registered phone a silent wake push: 204 if APNs accepts at least one, 409 if no phone
	 * is registered, and 502 if APNs rejects all attempts (releasing the 1-minute cooldown on failure).
	 * APNs rejections are logged by device ID, never by push token.
	 */
	private async wake(): Promise<Response> {
		const apple = this.applePush;
		if (!apple) throw new Refusal(501, "This relay has no Apple push key, so it can't wake the phone.");
		const registered = () =>
			this.sql.exec("SELECT device, token, environment FROM push_tokens").toArray() as { device: string; token: string; environment: string }[];
		const nobody = new Refusal(409, "No iPhone has registered for wake-ups with this relay yet.");
		if (registered().length === 0) throw nobody;

		// Made on the first wake, so a dataset stored before this relay could wake needs no upgrade.
		this.sql.exec(`
			CREATE TABLE IF NOT EXISTS waking (
				id INTEGER PRIMARY KEY CHECK (id = 1),
				sent_at INTEGER NOT NULL DEFAULT 0,   -- when the last wake was claimed, in seconds
				provider_token TEXT,                  -- the signed token that authorizes requests to Apple
				token_key TEXT,                       -- the team and key it was signed with
				token_issued_at INTEGER NOT NULL DEFAULT 0
			);
			INSERT OR IGNORE INTO waking (id) VALUES (1);
		`);
		// Claim the wake slot synchronously before awaiting token signing so concurrent requests cannot
		// both generate fresh provider tokens within APNs's 20-minute limit.
		const at = now();
		const claimed = this.sql.exec("UPDATE waking SET sent_at = ? WHERE sent_at <= ? RETURNING sent_at", at, at - wakeIntervalSeconds).toArray();
		if (claimed.length === 0) throw new Refusal(429, "The phone was woken less than a minute ago.");
		// A wake that sent nothing spent no push, so it doesn't hold the next one back. Only this claim: a later one is kept.
		const release = () => this.sql.exec("UPDATE waking SET sent_at = 0 WHERE sent_at = ?", at);

		let providerToken: string;
		try {
			providerToken = await this.providerToken(apple);
		} catch (error) {
			release();
			console.error(`The Apple push key can't be used: ${error}`);
			throw new Refusal(501, "This relay's Apple push key can't be used, so it can't wake the phone. The relay's log says why.");
		}
		// Read now, not before the token was signed: a phone may have been removed, or have registered a new token, meanwhile.
		const phones = registered();
		if (phones.length === 0) {
			release();
			throw nobody;
		}

		let accepted = 0;
		for (const phone of phones) {
			// A short timeout, so an unreachable Apple doesn't keep the Mac's request hanging. Cleared once Apple
			// answers, so no timer outlives the request.
			const timeout = new AbortController();
			const timer = setTimeout(() => timeout.abort(), 10_000);
			try {
				const host = phone.environment === "development" ? "api.sandbox.push.apple.com" : "api.push.apple.com";
				const response = await fetch(`https://${host}/3/device/${phone.token}`, {
					method: "POST",
					headers: {
						authorization: `bearer ${providerToken}`,
						"apns-push-type": "background",
						// Background pushes must use priority 5; 10 is an error.
						"apns-priority": "5",
						"apns-topic": apple.topic,
						"apns-expiration": String(at + pushExpirySeconds),
					},
					// `content-available` makes it silent: iOS wakes the app in the background without showing anything.
					body: JSON.stringify({ aps: { "content-available": 1 }, healthpane: { source: "relay", sentAt: at } }),
					signal: timeout.signal,
				});
				if (response.status === 200) {
					// Nothing to read, and a body left unread would hold the connection to Apple.
					await response.body?.cancel();
					accepted += 1;
					continue;
				}
				const reason = ((await response.json().catch(() => ({}))) as { reason?: string }).reason;
				console.warn(`Apple refused a wake push to device ${phone.device}: ${response.status} ${reason ?? ""}`);
				// The token will never work again: the app was deleted or the token expired (410), or it isn't a token
				// for this server. The phone registers a fresh one on its next launch, and only this token goes: it may
				// have registered one while this request waited. Not on a 403 or `DeviceTokenNotForTopic`: those mean
				// the relay's own key or topic is wrong, and forgetting would wipe every phone's token.
				if (response.status === 410 || (response.status === 400 && reason === "BadDeviceToken")) {
					this.sql.exec("DELETE FROM push_tokens WHERE device = ? AND token = ?", phone.device, phone.token);
				}
				// Apple no longer takes the kept provider token, so the next wake signs another. Not when it says there
				// were too many: a new one then is what it is objecting to.
				if (response.status === 403 && (reason === "InvalidProviderToken" || reason === "ExpiredProviderToken")) {
					this.sql.exec("UPDATE waking SET provider_token = NULL WHERE provider_token = ?", providerToken);
				}
			} catch (error) {
				console.warn(`Couldn't send a wake push to device ${phone.device}: ${error}`);
			} finally {
				clearTimeout(timer);
			}
		}
		if (accepted === 0) {
			release();
			throw new Refusal(502, "Apple didn't accept the wake push. The relay's log says why.");
		}
		return noContent();
	}

	/**
	 * Returns a cached APNs provider JWT or signs a new ES256 token.
	 * Persisted in SQLite across Durable Object evictions to stay within APNs's provider-token refresh limit,
	 * and keyed by a hash of the signing credentials so key rotations take effect immediately.
	 */
	private async providerToken(apple: ApplePushKey): Promise<string> {
		const at = now(), signedWith = `${apple.teamID}/${apple.keyID}/${await sha256Hex(apple.key)}`;
		const kept = this.sql.exec("SELECT provider_token, token_key, token_issued_at FROM waking").one();
		if (typeof kept.provider_token === "string" && kept.token_key === signedWith && at - Number(kept.token_issued_at) < providerTokenSeconds) {
			return kept.provider_token;
		}
		const der = Uint8Array.from(atob(apple.key.replace(/-----[^-]+-----|\s/g, "")), (character) => character.charCodeAt(0));
		const key = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
		const part = (value: unknown) => base64URL(new TextEncoder().encode(JSON.stringify(value)));
		const signingInput = `${part({ alg: "ES256", kid: apple.keyID })}.${part({ iss: apple.teamID, iat: at })}`;
		// Web Crypto signs in the raw 64-byte r‖s form a JWT carries, not DER.
		const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(signingInput));
		const token = `${signingInput}.${base64URL(new Uint8Array(signature))}`;
		this.sql.exec("UPDATE waking SET provider_token = ?, token_key = ?, token_issued_at = ?", token, signedWith, at);
		return token;
	}

	/**
	 * The device whose token the request carries, or `null` when it carries the setup token and that is allowed.
	 * A dataset nobody has registered a device for has no tables, and only the setup token gets past this.
	 */
	private authorize(who: Credentials, allowSetup = false): Device | null {
		if (this.tablesExist()) {
			const row = this.sql.exec("SELECT device, role FROM devices WHERE token_hash = ?", who.hash).toArray()[0];
			if (row) {
				// At most once a day, so a Mac asking every minute doesn't write every minute.
				this.sql.exec("UPDATE devices SET seen_at = ? WHERE device = ? AND seen_at < ?", now(), row.device, now() - 86_400);
				return { id: row.device as string, role: row.role as Role };
			}
		}
		if (allowSetup && who.isSetupToken) return null;
		throw new Refusal(401, "Unknown or revoked token.");
	}

	/**
	 * What the request's token is, worked out before anything is looked up. Hashing waits, and while a request
	 * waits others run, so the looking up (`authorize`) is kept apart and can be done again after every wait.
	 */
	private async credentials(request: Request): Promise<Credentials> {
		const header = request.headers.get("authorization") ?? "";
		if (!header.startsWith("Bearer ")) throw new Refusal(401, "Missing bearer token.");
		const hash = await sha256Hex(header.slice("Bearer ".length));
		// Hashes are compared, so the comparison takes the same time whatever the token's length.
		const encoder = new TextEncoder();
		const isSetupToken = (this.env.SETUP_TOKEN?.length ?? 0) >= minSetupTokenLength
			&& crypto.subtle.timingSafeEqual(encoder.encode(hash), encoder.encode(await sha256Hex(this.env.SETUP_TOKEN)));
		return { hash, isSetupToken };
	}

	// MARK: The dataset's store

	private tablesExist(): boolean {
		if (!this.hasTables && this.sql.exec("SELECT 1 FROM sqlite_master WHERE name = 'devices'").toArray().length > 0) {
			// Backfill `seen_at` for existing tables so upgraded devices are treated as active immediately.
			if (this.sql.exec("SELECT 1 FROM pragma_table_info('devices') WHERE name = 'seen_at'").toArray().length === 0) {
				this.sql.exec("ALTER TABLE devices ADD COLUMN seen_at INTEGER NOT NULL DEFAULT 0");
				this.sql.exec("UPDATE devices SET seen_at = ?", now());
			}
			this.hasTables = true;
		}
		return this.hasTables;
	}

	private createTables() {
		if (this.tablesExist()) return;
		this.sql.exec(`
			CREATE TABLE devices (
				device TEXT PRIMARY KEY,
				role TEXT NOT NULL,
				token_hash TEXT NOT NULL,
				served INTEGER NOT NULL DEFAULT 0, -- highest position the relay has sent this device
				acked INTEGER NOT NULL DEFAULT 0,  -- last position this Mac has applied; never above served
				seen_at INTEGER NOT NULL DEFAULT 0 -- when it last made a request, to the day
			);
			CREATE TABLE envelopes (
				position INTEGER PRIMARY KEY AUTOINCREMENT, -- arrival order; never reused
				batch TEXT NOT NULL UNIQUE,
				data BLOB NOT NULL,
				received_at INTEGER NOT NULL
			);
			CREATE INDEX envelopes_by_age ON envelopes (received_at);
			CREATE TABLE history (
				latest INTEGER NOT NULL DEFAULT 0, -- highest position ever stored
				floor INTEGER NOT NULL DEFAULT 0,  -- highest position ever deleted: history before it is gone
				held INTEGER NOT NULL DEFAULT 0,   -- bytes of envelopes stored now, for the cap
				resync_requested INTEGER NOT NULL DEFAULT 0
			);
			INSERT INTO history DEFAULT VALUES;
			-- Triggers keep the one history row in step with every insert and delete, whatever causes it.
			CREATE TRIGGER envelope_stored AFTER INSERT ON envelopes BEGIN
				UPDATE history SET latest = MAX(latest, new.position), held = held + length(new.data);
			END;
			CREATE TRIGGER envelope_deleted AFTER DELETE ON envelopes BEGIN
				UPDATE history SET floor = MAX(floor, old.position), held = held - length(old.data);
			END;
			CREATE TABLE push_tokens (
				device TEXT PRIMARY KEY,
				token TEXT NOT NULL,       -- the phone's Apple push token, lowercase hex
				environment TEXT NOT NULL  -- 'development' or 'production'
			);
			CREATE TABLE reports (
				device TEXT PRIMARY KEY,   -- the Mac that left it
				data BLOB NOT NULL         -- a sealed envelope the relay can't open
			);
		`);
		this.hasTables = true;
	}

	/**
	 * Envelopes after `after`, oldest first: at most `limit`, and about `byteBudget` bytes, but always one
	 * if there is one. Picked from sizes alone first, so a backlog of large envelopes loads one page only.
	 */
	page(after: number, limit: number, byteBudget: number): { envelopes: { position: number; data: Uint8Array }[]; hasMore: boolean } {
		const sizes = this.sql.exec(
			"SELECT position, length(data) AS size FROM envelopes WHERE position > ? ORDER BY position LIMIT ?", after, limit + 1,
		).toArray();
		let last: number | undefined;
		let count = 0;
		let total = 0;
		for (const row of sizes) {
			if (count === limit || (count > 0 && total + (row.size as number) > byteBudget)) break;
			last = row.position as number;
			count += 1;
			total += row.size as number;
		}
		if (last === undefined) return { envelopes: [], hasMore: false };
		const rows = this.sql.exec("SELECT position, data FROM envelopes WHERE position > ? AND position <= ? ORDER BY position", after, last).toArray();
		return {
			envelopes: rows.map((row) => ({ position: row.position as number, data: new Uint8Array(row.data as ArrayBuffer) })),
			hasMore: count < sizes.length,
		};
	}

	private status(): { floor: number; latest: number; resyncRequested: boolean; acknowledged: number } {
		const history = this.sql.exec("SELECT latest, floor, resync_requested FROM history").one();
		// The lowest of the Macs' acknowledgments, 0 with no Mac. The relay's own bookkeeping: the phone
		// takes "the Mac has it" only from the Mac's signed report.
		const acknowledged = this.sql.exec("SELECT COALESCE(MIN(acked), 0) AS acknowledged FROM devices WHERE role = 'mac'").one().acknowledged;
		return {
			floor: history.floor as number,
			latest: history.latest as number,
			resyncRequested: history.resync_requested === 1,
			acknowledged: acknowledged as number,
		};
	}

	/**
	 * Deletes envelopes acknowledged by every recently active Mac. Macs unseen for longer than `ABSENCE_DAYS`
	 * stop holding back pruning so abandoned devices cannot fill the dataset cap; if an absent Mac returns,
	 * it receives 410 Gone and recovers via resync. When no Mac is recently active, MIN(acked) is NULL and
	 * nothing is deleted.
	 */
	private pruneAcknowledged() {
		this.sql.exec(
			"DELETE FROM envelopes WHERE position <= (SELECT MIN(acked) FROM devices WHERE role = 'mac' AND seen_at >= ?)",
			now() - Number(this.env.ABSENCE_DAYS) * 86_400,
		);
	}

	/** Deletes envelopes past the retention period. Runs whenever one is stored, so no background job is needed. */
	private deleteExpired() {
		this.sql.exec("DELETE FROM envelopes WHERE received_at < ?", now() - Number(this.env.RETENTION_DAYS) * 86_400);
	}
}

// MARK: Helpers

/**
 * The parts of an envelope's header the relay uses, or `null` if the bytes aren't laid out as an envelope
 * (docs/envelope-format.md). Only the layout is checked: the relay has no key to check a signature with.
 */
function envelopeHeader(data: Uint8Array): { dataset: string; batch: string; producer: string } | null {
	const headerBytes = 94;
	const signatureBytes = 64;
	if (data.length > maxEnvelopeBytes || data.length < headerBytes + 4 + signatureBytes) return null;
	const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
	// "HPEN", version 1, compression 0. Then the ciphertext's length, the ciphertext and the signature, and nothing after.
	if (view.getUint32(0) !== 0x4850454e || data[4] !== 1 || data[5] !== 0) return null;
	if (data.length !== headerBytes + 4 + view.getUint32(headerBytes) + signatureBytes) return null;
	const id = (offset: number) => {
		const hex = [...data.subarray(offset, offset + 16)].map((byte) => byte.toString(16).padStart(2, "0")).join("").toUpperCase();
		return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
	};
	return { dataset: id(6), batch: id(46), producer: id(62) };
}

function now(): number {
	return Math.floor(Date.now() / 1000);
}

/** A device ID from the path, in the uppercase form the store uses. */
function uuid(text: string): string {
	if (!uuidPattern.test(text)) throw new Refusal(400, `Not a valid ID: ${text}`);
	return text.toUpperCase();
}

function integer(text: string | null): number | null {
	return text !== null && /^-?\d{1,15}$/.test(text) ? Number(text) : null;
}

/** The request's body, refused with 413 as soon as it is over `limit`, without reading the rest. */
async function bytes(request: Request, limit: number): Promise<Uint8Array> {
	const tooLarge = new Refusal(413, "That is larger than this relay accepts.");
	if (Number(request.headers.get("content-length") ?? 0) > limit) throw tooLarge;
	const data = new Uint8Array(limit);
	let size = 0;
	for await (const chunk of request.body ?? []) {
		if (size + chunk.byteLength > limit) throw tooLarge;
		data.set(chunk, size);
		size += chunk.byteLength;
	}
	return data.slice(0, size);
}

async function json(request: Request): Promise<Record<string, unknown>> {
	try {
		const value: unknown = JSON.parse(new TextDecoder().decode(await bytes(request, 4096)));
		if (typeof value === "object" && value !== null && !Array.isArray(value)) return value as Record<string, unknown>;
	} catch (error) {
		if (error instanceof Refusal) throw error;
	}
	throw new Refusal(400, "The request isn't the JSON this relay expects.");
}

async function sha256Hex(data: string | Uint8Array): Promise<string> {
	const digest = await crypto.subtle.digest("SHA-256", typeof data === "string" ? new TextEncoder().encode(data) : data);
	return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

function same(a: Uint8Array, b: Uint8Array): boolean {
	return a.length === b.length && a.every((byte, index) => byte === b[index]);
}

function base64(data: Uint8Array): string {
	let text = "";
	// In pieces: one call with a megabyte of arguments overflows the stack.
	for (let offset = 0; offset < data.length; offset += 0x8000) text += String.fromCharCode(...data.subarray(offset, offset + 0x8000));
	return btoa(text);
}

/**
 * Builds the APNs configuration when all four `APNS_*` env vars are present, trimming trailing newlines
 * that CLI secret uploads commonly introduce.
 */
export function applePushKey(env: Pick<Env, "APNS_KEY" | "APNS_KEY_ID" | "APNS_TEAM_ID" | "APNS_TOPIC">): ApplePushKey | undefined {
	const [key, keyID, teamID, topic] = [env.APNS_KEY, env.APNS_KEY_ID, env.APNS_TEAM_ID, env.APNS_TOPIC].map((value) => value?.trim());
	return key && keyID && teamID && topic ? { key, keyID, teamID, topic } : undefined;
}

function base64URL(data: Uint8Array): string {
	return base64(data).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

function reply(body: unknown, status: number): Response {
	return Response.json(body, { status });
}

function noContent(): Response {
	return new Response(null, { status: 204 });
}

/** The same shape of error the Swift relay answers with. */
function refuse(refusal: Refusal): Response {
	return reply({ error: { message: refusal.message } }, refusal.status);
}
