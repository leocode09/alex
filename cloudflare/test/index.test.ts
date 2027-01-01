import { env, SELF } from "cloudflare:test";
import { beforeAll, expect, it } from "vite-plus/test";

beforeAll(async () => {
	await env.RELEASES.put("manifest.json", JSON.stringify({ version: "1.0.16+17" }));
	await env.RELEASES.put("alex-pos.apk", "latest-apk-bytes");
	await env.RELEASES.put("releases/apk-v1.0.16-17/alex-pos.apk", "pinned-apk-bytes");
});

it("serves the OTA manifest without caching", async () => {
	const res = await SELF.fetch("https://alex.test/updates/manifest.json");
	expect(res.status).toBe(200);
	expect(res.headers.get("cache-control")).toBe("no-cache");
	expect(await res.json()).toEqual({ version: "1.0.16+17" });
});

it("serves the release the manifest names as the download", async () => {
	const res = await SELF.fetch("https://alex.test/download/alex-pos.apk");
	expect(res.status).toBe(200);
	expect(res.headers.get("content-type")).toBe("application/vnd.android.package-archive");
	expect(res.headers.get("content-disposition")).toContain("alex-pos.apk");
	expect(await res.text()).toBe("pinned-apk-bytes");
});

it("falls back to the stored copy when that release is missing", async () => {
	for (const manifest of [JSON.stringify({ version: "9.9.9+99" }), "not json"]) {
		await env.RELEASES.put("manifest.json", manifest);
		const res = await SELF.fetch("https://alex.test/download/alex-pos.apk");
		expect(await res.text()).toBe("latest-apk-bytes");
	}
	await env.RELEASES.put("manifest.json", JSON.stringify({ version: "1.0.16+17" }));
});

it("serves pinned release files as immutable", async () => {
	const res = await SELF.fetch("https://alex.test/releases/apk-v1.0.16-17/alex-pos.apk");
	expect(res.status).toBe(200);
	expect(res.headers.get("cache-control")).toContain("immutable");
	expect(await res.text()).toBe("pinned-apk-bytes");
});

it("supports range requests so interrupted downloads resume", async () => {
	const res = await SELF.fetch("https://alex.test/download/alex-pos.apk", {
		headers: { range: "bytes=0-5" },
	});
	expect(res.status).toBe(206);
	expect(res.headers.get("content-range")).toBe("bytes 0-5/16");
	expect(await res.text()).toBe("pinned");
});

it("returns 404 for a missing release and rejects writes", async () => {
	expect((await SELF.fetch("https://alex.test/releases/nope/alex-pos.apk")).status).toBe(404);
	expect((await SELF.fetch("https://alex.test/updates/manifest.json", { method: "POST" })).status).toBe(405);
});
