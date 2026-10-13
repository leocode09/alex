# Super admin setup

This app ships a hidden super-admin panel that lets an operator approve
businesses, manage each shop's licence (enabled, expiry, features, forced
PINs, notice), see every installation and block a device.

The panel is reached by **long-pressing the "About" row in Settings**.
Only Firebase accounts listed in `/admins/{uid}` can sign in; everybody
else gets "This account is not authorized for admin access." and is
signed out.

## One-time Firebase Console setup

### 1. Enable authentication providers

Every POS user signs in with a **phone number + password** (see
[`lib/services/cloud/user_auth_service.dart`](../lib/services/cloud/user_auth_service.dart)).
Under the hood this uses the native **Email/Password** provider keyed by a
synthetic email derived from the normalized phone
(`<phoneKey>@phone.alex-pos.app`) — no SMS, no backend. The resulting
Firebase uid is **stable**, so a returning owner is always recognized as
the owner of their shop even after a reinstall or new device. The
super-admin panel also uses **Email/Password** (on a separate named
Firebase app instance).

> Anonymous auth is **no longer used** for identity. You can leave the
> Anonymous provider disabled.

**Preferred (from repo root):** `firebase.json` already lists the
providers. Deploy with a recent Firebase CLI (v15.15+):

```bash
npx -y firebase-tools@latest deploy --only auth,firestore:rules
```

Business registration and cloud sync need **both** the Email/Password
provider and the rules in [`firestore.rules`](../firestore.rules). If
either is missing, owners see sign-in or permission-denied errors on
**Register business**, and staff see permission-denied when submitting a
**Join a business** request.

**Manual (Console):** Firebase Console → **Build → Authentication →
Sign-in method** → enable **Email/Password**. Magic links and social
providers are not required.

### Identity model & data layout

- `/users/{uid}` — per-user profile: `phone`, `phoneKey` (normalized),
  `displayName`, and a best-effort pointer to the current `shopId` / `role`
  so a fresh device restores membership after login. A user owns only
  their own doc.
- `/shops/{shopId}` — carries `ownerUid`, `ownerPhone`, and
  `ownerPhoneKey` (normalized). System admins approve shops
  (`approvalStatus`), owners approve staff.
- **Ownership claim / migration:** when a user logs in, the app re-binds
  any shop whose `ownerPhoneKey` matches their phone to their current uid
  (changing only `ownerUid` / `ownerName`, enforced by the
  `isOwnershipClaim` rule). This is how legacy anonymous-uid owners
  recover their shop and how owners move to a new device.

### 2. Create the first admin user

1. Firebase Console → **Build → Authentication → Users → Add user**
2. Enter the admin's email + password. Copy the generated **User UID**.

### 3. Allowlist the UID in Firestore

1. Firebase Console → **Build → Firestore Database → Data**
2. Create collection `admins`.
3. Inside it, create a document whose **Document ID is the UID** you
   copied above. Any payload works; a single field
   `{ name: "owner" }` is fine.

```text
/admins/<uid>
  name:  "owner"
  email: "you@example.com"  // optional, for your own bookkeeping
```

To add another admin later, repeat steps 2–3 for the new user.

### 4. Deploy the security rules

The file [`firestore.rules`](../firestore.rules) at the repo root
enforces all admin-only access. Deploy it once, then again whenever it
changes:

```bash
npx -y firebase-tools@latest deploy --only firestore:rules
```

If you are using the Firebase Console UI, paste the contents of
`firestore.rules` into **Firestore Database → Rules → Publish**.

## What the admin can do

The panel has two tabs. Lists are read **once per admin session** with a
one-shot `get()` (pull down to refresh); search and filters run on the
cached list. Nothing in the panel keeps a live listener open.

| Screen        | What it shows / does |
| ------------- | -------------------- |
| Shops         | Every shop, businesses awaiting review first. Search by name, code, owner or phone; filter All / Pending / Active / Expiring / Expired / Disabled / Rejected. |
| Shop detail   | Approve / reject the business; enable / disable the shop; licence expiry (+30 d / +90 d / +1 year, set a date, remove); per-feature on/off and "force PIN"; a notice shown on the lock screen; members list; devices that reported this shop; totals of the last 7 days of usage. |
| Devices       | Every install, most recently seen first (installs that never reported a time are listed last). Search by device, shop, user, model; filter All / Active (7 d) / Inactive / Blocked. |
| Device detail | Last seen, first seen, app version, platform, model, user uid, shop (links to the shop), and **Block / Unblock**. |

Licence extensions run in a transaction that reads the current server
value: they add to the existing expiry while it is still in the future,
otherwise they count from today. Expiries are stored as Firestore
timestamps at 23:59:59 local time of the chosen day.

### Feature keys

`FeatureKey` (see [`lib/models/license_policy.dart`](../lib/models/license_policy.dart)) enumerates the gated features:

- `sales` — creating / editing sales & receipts
- `inventoryEdit` — creating / editing / deleting products
- `reports` — reports & dashboard analytics routes
- `printing` — receipt auto-print and manual reprint
- `cloudSync` — Firestore cloud sync
- `lanSync` — LAN sharing between the shop's devices

When a feature is disabled:

- UI actions show an "[Feature] has been disabled by the administrator" dialog.
- Background services (cloud sync, LAN sharing) refuse to start.

### How a device computes its licence

The app merges two docs into one `LicensePolicy`:

1. `/shops/{shopId}` — `enabled`, `licenseExpiresAt`, `featureFlags.<key>`,
   `pinForcedFlags.<key>`, `notice`.
2. `/devices/{installId}` — `blocked`.

Missing fields mean "allowed". A disabled shop, an expiry in the past, or
a blocked device sends the app to `/license-locked` (the admin routes stay
reachable). The app re-checks the lock by itself when a known expiry
passes. If a listener fails (offline, quota, permissions) the last known
policy is kept and the listener is re-attached with backoff, so an error
never lifts or invents a block. Signed-out installs have no policy.

Older per-device fields (`expiresAt`, `featureOverrides`) are no longer
read by the app.

## Data written by every install

Each install reports itself to `/devices/{installId}` (`installId` is a
random UUID stored on the device; clearing app data creates a new one):

```text
/devices/<installId>
  uid, shopId, shopName, deviceName, platform, model, appVersion,
  lastSeenAt (server time), firstSeenAt (server time, first report only)
```

The report is a single `set(merge)` without a read, sent on app start or
resume only when the last report is older than 12 hours, and right away
when the user, shop, display name or app version changes. Devices never
write the admin fields: `blocked`, `expiresAt`, `featureOverrides`,
`notice`.

Usage counters go only to `/shops/{shopId}/usageDaily/{yyyy-MM-dd}`
(`appOpens`, `salesCount`, `salesAmountCents`, `receiptsPrinted`,
`productsEdited`, plus `day`, `shopId`, `lastUpdatedAt`) using
`FieldValue.increment`. Events are buffered on the device and flushed at
most every 30 minutes and when the app goes to the background (at most
every 10 minutes), only once the user is approved for the shop. Buffered
events older than 31 days are dropped.

### Quota per device per day (typical shop)

| Source               | Reads | Writes |
| -------------------- | ----- | ------ |
| Device report        | 0     | 1–3    |
| Licence listeners    | ~2 + 1 per admin change | 0 |
| Usage flush          | 0     | ~5–25 (one per flush that has events) |

The admin panel costs one read per shop / device listed (once per
session or refresh) plus, per opened shop, its members, its devices and
up to 7 usage docs.

## Resetting a user's password

Passwords are reset out of band — there is no in-app self-service reset
(the synthetic phone email cannot receive a reset link). When a user
forgets their password, the app's **Forgot password?** link tells them to
contact support. To reset it:

1. Firebase Console → **Build → Authentication → Users**.
2. Find the user by their synthetic email
   `<phoneKey>@phone.alex-pos.app` (e.g. a `0784712870` login normalizes
   to `250784712870@phone.alex-pos.app`).
3. Use the row's **⋮ → Reset password** (or set a temporary password) and
   share the new password with the user.

The uid never changes, so the user keeps their shop, role, and data.

## One-time data migration

After deploying the rules, run the cleanup script once with the Firebase
CLI logged in as a project owner/editor:

```bash
node scripts/migrate_accounts.js          # dry run (report only)
node scripts/migrate_accounts.js --apply  # backfill ownerPhoneKey
node scripts/migrate_accounts.js --apply --dedup  # also tombstone duplicate shops
```

It backfills `ownerPhoneKey` on existing shops (so the in-app claim can
find them), reports duplicate shops and orphaned member docs, and — with
`--dedup` — soft-tombstones the non-canonical duplicates. Existing owners
then just register/log in with their phone number; the app claims their
shop automatically. Stale staff member docs (old anonymous uids) are
removed by the owner from the **Team** screen.

## Operational notes

- Admin sign-in uses a **named Firebase app** (`"admin"`). This keeps
  the POS user's session intact while the admin is signed in, so device
  reports and usage counters never point at the admin account.
- An account that signs in but has no `/admins/{uid}` doc (rules answer
  `permission-denied` for non-admins) is signed out immediately.
- The admin session lives in memory only. Admins must re-authenticate
  on every app restart — this is intentional, since losing a device
  with an active admin session should not hand admin rights to its
  next holder.
- `firestore.indexes.json` needs no composite indexes for the panel: it
  only uses whole-collection reads, `devices where shopId ==` and
  `usageDaily where day >=` (automatic single-field indexes).
