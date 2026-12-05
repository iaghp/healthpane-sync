// The setup token is a secret, set with `wrangler secret put` and kept out of `wrangler.jsonc`, so the types
// `wrangler types` makes from that file don't know it unless a local `.dev.vars` happens to hold one.
//
// The four `APNS_*` values are the Apple push key that lets a Mac wake the iPhone (docs/self-hosting.md). All four
// turn waking on; `APNS_KEY`, the contents of the `.p8` file, is a secret too.
interface Env {
	SETUP_TOKEN: string;
	APNS_KEY?: string;
	APNS_KEY_ID?: string;
	APNS_TEAM_ID?: string;
	APNS_TOPIC?: string;
}
declare namespace Cloudflare {
	interface Env {
		SETUP_TOKEN: string;
		APNS_KEY?: string;
		APNS_KEY_ID?: string;
		APNS_TEAM_ID?: string;
		APNS_TOPIC?: string;
	}
}
