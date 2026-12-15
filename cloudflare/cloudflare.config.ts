import { bindings, defineConfig } from "cf/config";
import * as entrypoint from "./src/index.ts" with { type: "cf-worker" };

/**
 * ALEX on Cloudflare (phase 1: downloads + OTA updates).
 *
 * - Static assets: the Flutter web build (`../build/web`, see vite.config.ts),
 *   which includes the mobile download page at /download/. Unknown paths fall
 *   back to index.html so the web app's routes work.
 * - R2 bucket `alex-releases`: APKs and the OTA `manifest.json`, uploaded
 *   by `scripts/publish_release.mjs`.
 * - The Worker serves /updates/manifest.json (OTA), /download/alex-pos.apk (latest) and
 *   /releases/<tag>/<file> (pinned, immutable) straight from R2.
 */
export default defineConfig({
	// Leocode09@gmail.com's Account.
	accountId: "ff85691539cd946dc9cd644cbb7afe84",
	worker: {
		name: "alex-pos",
		compatibilityDate: "2026-11-27",
		entrypoint,
		assets: {
			htmlHandling: "auto-trailing-slash",
			notFoundHandling: "single-page-application",
			runWorkerFirst: ["/updates/manifest.json", "/download/alex-pos.apk", "/releases/*", "/diag"],
		},
		env: {
			RELEASES: bindings.r2({ name: "alex-releases" }),
		},
	},
});
