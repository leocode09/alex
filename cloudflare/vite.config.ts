import { cloudflare } from "@cloudflare/vite-plugin";
import { defineConfig } from "vite-plus";

export default defineConfig({
	// The static site is the Flutter web build (`flutter build web` in the
	// repo root), which also carries web/download/ — the mobile download page.
	publicDir: "../build/web",
	plugins: [cloudflare()],
	fmt: { useTabs: true },
	lint: {
		options: { typeAware: true, typeCheck: true },
	},
});
