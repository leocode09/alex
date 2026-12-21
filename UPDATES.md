# Shipping updates to ALEX (outside the Play Store)

ALEX is distributed as a raw APK. The in-app updater silently checks a published
manifest on launch, downloads newer builds in the background, verifies SHA-256
integrity, and shows a green **Install** banner when ready.

---

## How it works

1. App launches → `UpdateService.start()` fetches `manifest.json` over HTTPS.
2. If `manifest.version` is newer than the installed build, the APK downloads
   silently to app-scoped storage.
3. After hash verification, a green banner appears: **ALEX {version} is ready.**
4. The user taps **Install** → Android package installer opens.
5. Users can also trigger a check manually in **Settings → Check for Updates**
   (long-press that tile to configure the manifest URL on-device).

No Play Store involvement. No re-signing of the user's device required beyond
the one-time "Install unknown apps" permission Android shows automatically.

---

## Manifest format

Host a JSON file shaped like this over HTTPS (MarkEase / DimeSchool protocol):

```json
{
  "id": "abc215d6-d868-e20c-dad3-fad6e3df606a",
  "createdAt": "2026-07-11T00:00:00.000Z",
  "version": "1.0.5+6",
  "runtimeVersion": "1.0.5+6",
  "platforms": {
    "android": {
      "launchAsset": {
        "hash": "3MTQHsKKBK7RnBb6ATl53eG7v4b29JkoemEnebD4_bI",
        "key": "209e47c0a53beec43565c37e47082989",
        "contentType": "application/vnd.android.package-archive",
        "fileExtension": ".apk",
        "url": "https://github.com/leocode09/alex/releases/download/apk-v1.0.5-6/alex-pos.apk"
      }
    }
  }
}
```

- `version` / `runtimeVersion` — semver string compared against the installed
  build (`1.0.4+5` from `pubspec.yaml`). **Always bump the `+N` build number
  for every release, even for hotfixes.**
- `hash` — base64url SHA-256 of the APK bytes (verified before install).
- `key` — md5 hex content address (used for on-disk filename).
- `url` — pinned to the release tag (never `latest`) so published assets are
  immutable.

Generate manifests with `scripts/make_update_manifest.mjs`.

---

## Signing (read before every release)

Android only installs an update signed with the **same key** as the installed
app. Releases up to 1.0.13+14 were each signed with a different throwaway debug
key, so OTA updates failed with "App not installed". From 1.0.14+15 every
release is signed with one permanent key:

- Keystore: `%USERPROFILE%\.alex-signing\alex-release.jks` (alias `alex`),
  credentials in `%USERPROFILE%\.alex-signing\key.properties`. **Back both up
  somewhere safe. If they're lost, no installed phone can ever update again.**
- Local builds read `android/key.properties` (git-ignored; copy it from
  `.alex-signing`). CI reads the `ALEX_KEYSTORE_BASE64` and
  `ALEX_KEYSTORE_PASSWORD` repository secrets and refuses to build without them.
- Without either, `flutter build apk --release` falls back to the debug key.
  Never publish such a build. Check with
  `apksigner verify --print-certs <apk>`. The SHA-256 must be
  `e76dee5b5b8299f2cc251ff754ffa3bd67be7e1e9dbcc0ead061558707f8319c`.

---

## Hosting: Cloudflare (Worker `alex-pos` + R2 bucket `alex-releases`)

Releases live in R2 on the Leocode09 Cloudflare account and are served by the
`alex-pos` Worker (`cloudflare/`), which also hosts the Flutter web app and the
mobile download page:

| URL | What |
| --- | --- |
| `https://alex-pos.dimerw.workers.dev/updates/manifest.json` | OTA manifest the app polls (`UpdateService.defaultManifestUrl`) |
| `https://alex-pos.dimerw.workers.dev/download/` | Download page (QR target, `AppShareConfig.downloadUrl`) |
| `https://alex-pos.dimerw.workers.dev/download/alex-pos.apk` | Latest APK |
| `https://alex-pos.dimerw.workers.dev/releases/<tag>/alex-pos.apk` | Pinned APK per release (immutable) |

`/manifest.json` (no `/updates/`) is the web app's PWA manifest, not the OTA
one. A saved per-device override that still points at the old GitHub URL is
ignored, so those phones follow the move too.

### One-time setup on a new machine

```powershell
cd cloudflare
npm install
npx cf auth login   # Leocode09 account
```

### Cutting a release

1. Bump `pubspec.yaml` (`version: 1.1.6+44` — the `+N` code MUST increase).
   Every part of the version stays 0 to 9 (owner's rule since 1.1.0): after
   `1.1.9` comes `1.2.0`, after `1.9.9` comes `2.0.0`; `publish_release.mjs`
   refuses anything else. (1.0.x ran up to 1.0.36 before the rule.)
2. Build: `flutter build apk --release` (signed with the permanent key above).
3. Publish to R2 from `main`:

   ```powershell
   node scripts/publish_release.mjs
   ```

   It reads the version from `pubspec.yaml`, tags it `apk-v1.0.17-18`, writes
   the manifest with Cloudflare URLs, uploads the pinned APK + manifest, then
   the latest APK, and the latest manifest **last**, and checks the live
   manifest. `--dry-run` previews; `--force` re-publishes an existing tag.

### Deploying the Worker / web app

```powershell
flutter build web --release          # the Worker's static assets are build/web
cd cloudflare
npx vp test run                      # Worker tests
npx cf deploy
```

### Transition from GitHub Releases

Phones on 1.0.16 or older poll the GitHub manifest. Publish the **first**
Cloudflare-pointing build (1.0.17+) to both places — `publish_release.mjs`
and, once, the old `gh release create … --latest` with a manifest from
`make_update_manifest.mjs --base-url https://alex-pos.dimerw.workers.dev` —
so they upgrade and from then on check Cloudflare. After that, GitHub Releases
and the "Build Latest APK" Action are no longer used for OTA. Old QR codes
pointing at `alex-pos.web.app` keep working while Firebase Hosting is up.

---

## Testing locally

1. Build and install APK with `version: 1.0.0+1`.
2. Bump to `1.0.0+2`, rebuild, generate `manifest.json` and host both files
   somewhere reachable from the device (a GitHub pre-release, a quick
   `python -m http.server` on your laptop, etc.).
3. Open the app → after a moment you should see the green Install banner.
4. Tap **Install**. First time only, Android asks you to allow "Install unknown
   apps" for ALEX. After granting, the installer screen appears.
5. Tap **Install** → ALEX restarts on the new version.

If nothing happens, use **Settings → Check for Updates** to force a check and
see error messages.

---

## Permissions note

`android/app/src/main/AndroidManifest.xml` declares
`REQUEST_INSTALL_PACKAGES`. Android shows the "Install unknown apps" prompt
the first time the installer is launched.

The `open_filex` plugin provides the required `FileProvider` so the downloaded
APK can be handed off to the system installer without any extra XML from you.
