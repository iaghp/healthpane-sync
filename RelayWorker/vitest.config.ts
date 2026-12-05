import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";

export default defineConfig({
	plugins: [
		cloudflareTest({
			wrangler: { configPath: "./wrangler.jsonc" },
			// A small cap, so a test can reach it with two envelopes.
			miniflare: { bindings: { SETUP_TOKEN: "test-setup-token-0123456789", MAX_DATASET_BYTES: "1500000" } },
		}),
	],
});
