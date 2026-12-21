/**
 * Gives one account owner access to every approved shop, for support: it
 * becomes an approved `owner` member of each shop (it shows on each shop's
 * Team page, and the shop's owner can remove it there), and the app's shop
 * switch (Settings) lists all of them through `/users/{uid}.ownerShopIds`.
 * The shops' own owners (`ownerUid`) never change.
 *
 * Run with the Firebase CLI logged in (`firebase login`) as a project
 * owner/editor:
 *
 *   node scripts/add_owner_to_all_shops.js --phone 999100000001 \
 *     --name "ALEX Support" --password-file <path>          # dry run
 *   node scripts/add_owner_to_all_shops.js ... --apply      # write
 *
 * Re-run it to add shops made since. Writes:
 *   - a Firebase Auth account `<phone>@phone.alex-pos.app` if there is none,
 *     with a generated password saved to --password-file (never printed);
 *   - /users/{uid}: profile, `shopId` (the first shop, only when it has
 *     none) and `ownerShopIds` (every approved, live shop);
 *   - shops/{id}/members/{uid}: approved owner, create-only (a shop where
 *     it is already a member is left as it is).
 * Shops not approved yet or deleted are skipped.
 */
const crypto = require('crypto');
const fs = require('fs');
const os = require('os');

const CLIENT_ID =
  '563584335869-fgrhgmd47bqnekij5i8b5pr03ho849e6.apps.googleusercontent.com';
const CLIENT_SECRET = 'j9iVZfS8kkCEFUPaAeJV0sAi';
const PROJECT = 'alex-pos';
const BASE = `https://firestore.googleapis.com/v1/projects/${PROJECT}/databases/(default)/documents`;
const AUTH = `https://identitytoolkit.googleapis.com/v1/projects/${PROJECT}`;
const EMAIL_DOMAIN = 'phone.alex-pos.app';
const PASSWORD_ALPHABET = 'abcdefghjkmnpqrstuvwxyz23456789';

const pick = (alphabet, n) =>
  Array.from(crypto.randomBytes(n), (b) => alphabet[b % alphabet.length]).join('');

async function getAccessToken() {
  const p = os.homedir() + '/.config/configstore/firebase-tools.json';
  const j = JSON.parse(fs.readFileSync(p, 'utf8'));
  const body = new URLSearchParams({
    client_id: CLIENT_ID,
    client_secret: CLIENT_SECRET,
    refresh_token: j.tokens.refresh_token,
    grant_type: 'refresh_token',
  });
  const r = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body,
  });
  const d = await r.json();
  if (!d.access_token) throw new Error('token exchange failed');
  return d.access_token;
}

let TOKEN = '';
const headers = () => ({
  Authorization: 'Bearer ' + TOKEN,
  'Content-Type': 'application/json',
  'X-Goog-User-Project': PROJECT,
});

async function getRaw(path) {
  const r = await fetch(`${BASE}/${path}`, { headers: headers() });
  const d = await r.json();
  if (d.error && d.error.status === 'NOT_FOUND') return null;
  if (d.error) throw new Error(path + ': ' + JSON.stringify(d.error));
  return d.fields || {};
}

async function listAll(collection) {
  const docs = [];
  let token = '';
  do {
    const q = `pageSize=300${token ? '&pageToken=' + encodeURIComponent(token) : ''}`;
    const r = await fetch(`${BASE}/${collection}?${q}`, { headers: headers() });
    const d = await r.json();
    if (d.error) throw new Error(collection + ': ' + JSON.stringify(d.error));
    for (const doc of d.documents || []) {
      docs.push({ id: doc.name.split('/').pop(), fields: doc.fields || {} });
    }
    token = d.nextPageToken || '';
  } while (token);
  return docs;
}

async function write(path, fields, { createOnly = false, mask = null } = {}) {
  const params = [];
  if (createOnly) params.push('currentDocument.exists=false');
  for (const f of mask || []) params.push('updateMask.fieldPaths=' + encodeURIComponent(f));
  const r = await fetch(`${BASE}/${path}${params.length ? '?' + params.join('&') : ''}`, {
    method: 'PATCH',
    headers: headers(),
    body: JSON.stringify({ fields }),
  });
  const d = await r.json();
  if (d.error) throw new Error('write ' + path + ': ' + JSON.stringify(d.error));
}

async function authCall(method, body) {
  const r = await fetch(`${AUTH}/${method}`, {
    method: 'POST',
    headers: headers(),
    body: JSON.stringify(body),
  });
  const d = await r.json();
  if (d.error) throw new Error(method + ': ' + JSON.stringify(d.error));
  return d;
}

const S = (s) => ({ stringValue: String(s) });
const T = (date) => ({ timestampValue: date.toISOString() });
const A = (values) => ({ arrayValue: { values } });
const str = (f) => (f && f.stringValue) || '';

const args = process.argv.slice(2);
const arg = (name) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};
const APPLY = args.includes('--apply');
const phoneKey = String(arg('--phone') || '').replace(/\D/g, '');
const name = (arg('--name') || 'ALEX Support').trim();
const passwordFile = arg('--password-file');
if (!phoneKey || !passwordFile) {
  console.error('usage: --phone <digits> [--name <name>] --password-file <path> [--apply]');
  process.exit(2);
}

(async () => {
  TOKEN = await getAccessToken();
  const email = `${phoneKey}@${EMAIL_DOMAIN}`;
  const found = await authCall('accounts:lookup', { email: [email] });
  let uid = found.users && found.users.length ? found.users[0].localId : null;

  const all = await listAll('shops');
  const shops = all.filter(
    (s) =>
      !(s.fields.deleted && s.fields.deleted.booleanValue) &&
      (str(s.fields.approvalStatus) || 'approved') === 'approved',
  );
  shops.sort((a, b) => str(a.fields.name).localeCompare(str(b.fields.name)));
  console.log(`Account ${name}, phone ${phoneKey}: ${uid ? 'exists' : 'new'}`);
  console.log(`${shops.length} approved shops (${all.length - shops.length} pending or deleted skipped)`);

  const missing = [];
  for (const s of shops) {
    const member = uid ? await getRaw(`shops/${s.id}/members/${uid}`) : null;
    if (!member) missing.push(s);
  }
  console.log(`to add as owner: ${missing.length}`);
  if (!APPLY) {
    console.log('Dry run. Re-run with --apply to write.');
    return;
  }

  const now = new Date();
  const iso = now.toISOString();
  if (!uid) {
    const password = pick(PASSWORD_ALPHABET, 10);
    const user = await authCall('accounts', { email, password, displayName: name });
    uid = user.localId;
    fs.writeFileSync(passwordFile, `${phoneKey}\n${password}\n`, { mode: 0o600 });
    console.log(`  made the account; its password is in ${passwordFile}`);
  }

  const profile = await getRaw(`users/${uid}`);
  const ids = shops.map((s) => S(s.id));
  if (!profile) {
    await write(`users/${uid}`, {
      phone: S('+' + phoneKey),
      phoneKey: S(phoneKey),
      displayName: S(name),
      role: S('owner'),
      shopId: S(shops[0].id),
      ownerShopIds: A(ids),
      createdAt: T(now),
      updatedAt: T(now),
    }, { createOnly: true });
  } else {
    await write(`users/${uid}`, { ownerShopIds: A(ids), updatedAt: T(now) },
      { mask: ['ownerShopIds', 'updatedAt'] });
  }
  console.log(`  users doc lists ${ids.length} shops`);

  for (const s of missing) {
    await write(`shops/${s.id}/members/${uid}`, {
      uid: S(uid),
      role: S('owner'),
      displayName: S(name),
      phone: S('+' + phoneKey),
      joinedAt: S(iso),
      approvalStatus: S('approved'),
      approvedAt: S(iso),
      approvedBy: S('add_owner_to_all_shops.js'),
    }, { createOnly: true });
  }
  console.log(`  added as owner to ${missing.length} shops`);
  console.log('Done.');
})().catch((e) => {
  console.error(e.message);
  process.exit(1);
});
