#!/usr/bin/env node
// Publishes a signed release APK to Cloudflare R2 (bucket `alex-releases`),
// served by the `alex-pos` Worker (cloudflare/src/index.ts):
//
//   releases/<tag>/alex-pos.apk    pinned APK (the manifest's download URL)
//   releases/<tag>/manifest.json   pinned copy of the manifest
//   manifest.json                  latest OTA manifest (/updates/manifest.json), uploaded after the pinned
//                                  APK it points at, so phones never see a version whose APK isn't there
//   alex-pos.apk                   latest APK, for /download/alex-pos.apk; last, so a slow or dropped
//                                  second upload does not hold phones back
//
// An upload that fails (slow connections drop) is tried 3 times.
//
// Usage (from the repo root, after `flutter build apk --release`):
//   node scripts/publish_release.mjs [--version 1.0.17+18] [--apk <path>] [--force] [--dry-run]
//
// --version defaults to pubspec.yaml; the tag is apk-v<version with + → ->.
// Refuses to overwrite a tag that is already published unless --force.
// Needs `npm install` in cloudflare/ and `cf auth login` to the account in
// cloudflare/cloudflare.config.ts.

import { execFileSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const BASE_URL = "https://alex-pos.dimerw.workers.dev";
const BUCKET = "alex-releases";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const args = { flags: new Set() };
for (let i = 2; i < process.argv.length; i++) {
  const a = process.argv[i];
  if (a === "--force" || a === "--dry-run") args.flags.add(a);
  else args[a.replace(/^--/, "")] = process.argv[++i];
}
const dryRun = args.flags.has("--dry-run");

const version =
  args.version ??
  /^version:\s*(\S+)/m.exec(readFileSync(join(root, "pubspec.yaml"), "utf8"))?.[1];
if (!version) throw new Error("no --version and none found in pubspec.yaml");
// Owner's rule (2026-12-20): every part of the version stays at 9 or below,
// so after 1.1.9 comes 1.2.0 and after 1.9.9 comes 2.0.0. The build code
// after + keeps counting up.
const parts = version.split("+")[0].split(".").map(Number);
if (parts.length !== 3 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 9)) {
  throw new Error(`version ${version}: each part must be 0 to 9 (after x.y.9 comes x.(y+1).0)`);
}
const tag = `apk-v${version.replace("+", "-")}`;
const apk = resolve(args.apk ?? join(root, "build/app/outputs/flutter-apk/app-release.apk"));
if (!existsSync(apk)) throw new Error(`APK not found: ${apk}`);

const pinnedUrl = `${BASE_URL}/releases/${tag}/alex-pos.apk`;
if (!args.flags.has("--force")) {
  const res = await fetch(pinnedUrl, { method: "HEAD" });
  if (res.ok) throw new Error(`${tag} is already published (${pinnedUrl}); pass --force to overwrite`);
}

// The manifest hashes the file named alex-pos.apk, so stage it under that name.
const outDir = join(root, "build/cloudflare-release", tag);
mkdirSync(outDir, { recursive: true });
const stagedApk = join(outDir, "alex-pos.apk");
copyFileSync(apk, stagedApk);
const manifest = join(outDir, "manifest.json");
execFileSync(process.execPath, [
  join(root, "scripts/make_update_manifest.mjs"),
  "--version", version, "--tag", tag, "--base-url", BASE_URL,
  "--android", stagedApk, "--out", manifest,
], { stdio: "inherit" });

const put = (key, file, contentType) => {
  console.log(`${dryRun ? "[dry run] " : ""}upload ${key}`);
  const cfArgs = ["r2", "objects", "put", key, "--bucket-name", BUCKET,
    "--file", file, "--content-type", contentType, "--quiet"];
  if (dryRun) cfArgs.push("--dry-run");
  // Run the project's pinned cf CLI through node (no shell, so no quoting issues).
  for (let attempt = 1; ; attempt++) {
    try {
      execFileSync(process.execPath, [join(root, "cloudflare/node_modules/cf/bin/cf"), ...cfArgs], {
        cwd: join(root, "cloudflare"),
        stdio: ["ignore", "ignore", "inherit"],
      });
      return;
    } catch (error) {
      if (attempt === 3) throw error;
      console.log(`upload of ${key} failed, trying again`);
    }
  }
};
const APK = "application/vnd.android.package-archive";
const JSON_TYPE = "application/json";
put(`releases/${tag}/alex-pos.apk`, stagedApk, APK);
put(`releases/${tag}/manifest.json`, manifest, JSON_TYPE);
put("manifest.json", manifest, JSON_TYPE);
put("alex-pos.apk", stagedApk, APK);

if (!dryRun) {
  const live = await (await fetch(`${BASE_URL}/updates/manifest.json`, { cache: "no-store" })).json();
  if (live.version !== version) throw new Error(`live manifest says ${live.version}, expected ${version}`);
  console.log(`published ${version} → ${BASE_URL}/updates/manifest.json`);
}
