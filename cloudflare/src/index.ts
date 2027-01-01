import { env } from "cloudflare:workers";

const APK_TYPE = "application/vnd.android.package-archive";

/**
 * R2 layout (written by scripts/publish_release.mjs):
 *   manifest.json                  OTA manifest, served at /updates/manifest.json for the newest release
 *   alex-pos.apk                   older copy of an APK, served at /download/ only if the newest is missing
 *   releases/<tag>/<file>          every release's files, never overwritten
 */
export default {
	async fetch(request) {
		const url = new URL(request.url);
		const path = url.pathname;

		if (path === "/diag" && request.method === "POST") {
			return storeDiag(request);
		}
		if (request.method !== "GET" && request.method !== "HEAD") {
			return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, HEAD" } });
		}

		if (path === "/updates/manifest.json") {
			// Phones poll this; always revalidate so a new release shows up.
			return serveObject(request, "manifest.json", "no-cache");
		}
		if (path === "/download/alex-pos.apk") {
			return serveObject(request, await newestApkKey(), "public, max-age=300", "alex-pos.apk");
		}
		const pinned = /^\/releases\/([A-Za-z0-9._+-]+)\/([A-Za-z0-9._+-]+)$/.exec(path);
		if (pinned) {
			const [, tag, file] = pinned;
			return serveObject(
				request,
				`releases/${tag}/${file}`,
				"public, max-age=31536000, immutable",
				file.endsWith(".apk") ? file : undefined,
			);
		}
		return new Response("Not found", { status: 404 });
	},
} satisfies ExportedHandler;

/** The APK phones update to: the release the OTA manifest names. */
async function newestApkKey(): Promise<string> {
	const fallback = "alex-pos.apk";
	try {
		const manifest = await env.RELEASES.get("manifest.json");
		const { version } = (await manifest?.json<{ version?: unknown }>()) ?? {};
		if (typeof version !== "string") return fallback;
		const key = `releases/apk-v${version.replace("+", "-")}/alex-pos.apk`;
		return (await env.RELEASES.head(key)) ? key : fallback;
	} catch {
		return fallback;
	}
}

const DIAG_MAX_BYTES = 256 * 1024;

/**
 * Freeze reports from the app (FreezeWatch): step trail, ANR main-thread
 * stack, phone model. Stored in R2 under diag/<day>/; read with
 * `cf r2 objects list/get` in cloudflare/. Write-only from the internet.
 */
async function storeDiag(request: Request): Promise<Response> {
	const length = Number(request.headers.get("content-length") ?? "0");
	if (length > DIAG_MAX_BYTES) {
		return new Response("Too large", { status: 413 });
	}
	const body = await request.text();
	if (body.length > DIAG_MAX_BYTES) {
		return new Response("Too large", { status: 413 });
	}
	try {
		JSON.parse(body);
	} catch {
		return new Response("Bad JSON", { status: 400 });
	}
	const now = new Date();
	const day = now.toISOString().slice(0, 10);
	const key = `diag/${day}/${now.getTime()}-${crypto.randomUUID()}.json`;
	await env.RELEASES.put(key, body, {
		httpMetadata: { contentType: "application/json" },
	});
	return new Response("ok", { status: 201 });
}

async function serveObject(
	request: Request,
	key: string,
	cacheControl: string,
	downloadName?: string,
): Promise<Response> {
	const object = await env.RELEASES.get(key, {
		range: request.headers,
		onlyIf: request.headers,
	});
	if (object === null) {
		return new Response("Not found", { status: 404 });
	}

	const headers = new Headers();
	object.writeHttpMetadata(headers);
	headers.set("etag", object.httpEtag);
	headers.set("cache-control", cacheControl);
	headers.set("accept-ranges", "bytes");
	if (key.endsWith(".apk")) {
		headers.set("content-type", APK_TYPE);
	} else if (key.endsWith(".json")) {
		headers.set("content-type", "application/json; charset=utf-8");
	}
	if (downloadName) {
		headers.set("content-disposition", `attachment; filename="${downloadName}"`);
	}

	// Conditional request matched (If-None-Match etc.): no body.
	if (!("body" in object)) {
		return new Response(null, { status: 304, headers });
	}

	const range = object.range as { offset?: number; length?: number } | undefined;
	if (range && request.headers.has("range")) {
		const offset = range.offset ?? 0;
		const length = range.length ?? object.size - offset;
		headers.set("content-range", `bytes ${offset}-${offset + length - 1}/${object.size}`);
		headers.set("content-length", String(length));
		return new Response(request.method === "HEAD" ? null : object.body, {
			status: 206,
			headers,
		});
	}

	headers.set("content-length", String(object.size));
	return new Response(request.method === "HEAD" ? null : object.body, { headers });
}
