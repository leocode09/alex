/**
 * Lists a shop's members with their sign-in activity, or deletes one
 * member's account (Firebase Auth user + /users doc + member doc).
 *
 * Run with the Firebase CLI logged in (`firebase login`) as a project
 * owner/editor:
 *
 *   node scripts/delete_member_account.js --shop <shopId>                       # list
 *   node scripts/delete_member_account.js --shop <shopId> --uid <uid>           # dry run
 *   node scripts/delete_member_account.js --shop <shopId> --uid <uid> --apply   # delete
 *
 * Refuses to delete the shop's owner (transfer ownership first with
 * transfer_shop_owner.js). Sales and other shop data stay: they are
 * attributed by device name, not by account. The deleted user's phone can
 * register again afterwards.
 */
const fs = require('fs');
const os = require('os');

const CLIENT_ID =
  '563584335869-fgrhgmd47bqnekij5i8b5pr03ho849e6.apps.googleusercontent.com';
const CLIENT_SECRET = 'j9iVZfS8kkCEFUPaAeJV0sAi';
const PROJECT = 'alex-pos';
const BASE = `https://firestore.googleapis.com/v1/projects/${PROJECT}/databases/(default)/documents`;
const AUTH = `https://identitytoolkit.googleapis.com/v1/projects/${PROJECT}`;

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

function val(v) {
  if (v == null) return null;
  if ('stringValue' in v) return v.stringValue;
  if ('integerValue' in v) return Number(v.integerValue);
  if ('doubleValue' in v) return v.doubleValue;
  if ('booleanValue' in v) return v.booleanValue;
  if ('timestampValue' in v) return v.timestampValue;
  if ('mapValue' in v) return flat(v.mapValue.fields);
  if ('arrayValue' in v) return (v.arrayValue.values || []).map(val);
  return null;
}

function flat(fields) {
  const o = {};
  for (const k in fields || {}) o[k] = val(fields[k]);
  return o;
}

const headers = (token) => ({
  Authorization: 'Bearer ' + token,
  'Content-Type': 'application/json',
  'x-goog-user-project': PROJECT,
});

async function get(token, path) {
  const r = await fetch(`${BASE}/${path}`, { headers: headers(token) });
  const d = await r.json();
  if (d.error) {
    if (d.error.code === 404) return null;
    throw new Error(path + ': ' + JSON.stringify(d.error));
  }
  return flat(d.fields);
}

async function list(token, path) {
  const docs = [];
  let pageToken = '';
  do {
    const url = `${BASE}/${path}?pageSize=300${
      pageToken ? '&pageToken=' + encodeURIComponent(pageToken) : ''
    }`;
    const r = await fetch(url, { headers: headers(token) });
    const d = await r.json();
    if (d.error) throw new Error(path + ': ' + JSON.stringify(d.error));
    for (const doc of d.documents || []) {
      docs.push({ id: doc.name.split('/').pop(), ...flat(doc.fields) });
    }
    pageToken = d.nextPageToken || '';
  } while (pageToken);
  return docs;
}

async function remove(token, path) {
  const r = await fetch(`${BASE}/${path}`, {
    method: 'DELETE',
    headers: headers(token),
  });
  if (!r.ok) throw new Error('delete ' + path + ': ' + (await r.text()));
}

async function authLookup(token, uids) {
  if (!uids.length) return {};
  const r = await fetch(`${AUTH}/accounts:lookup`, {
    method: 'POST',
    headers: headers(token),
    body: JSON.stringify({ localId: uids }),
  });
  const d = await r.json();
  if (d.error) throw new Error('auth lookup: ' + JSON.stringify(d.error));
  const out = {};
  for (const u of d.users || []) out[u.localId] = u;
  return out;
}

async function authDelete(token, uid) {
  const r = await fetch(`${AUTH}/accounts:delete`, {
    method: 'POST',
    headers: headers(token),
    body: JSON.stringify({ localId: uid }),
  });
  const d = await r.json();
  if (d.error) throw new Error('auth delete: ' + JSON.stringify(d.error));
}

const when = (ms) => (ms ? new Date(Number(ms)).toISOString().replace('.000', '') : '-');

const args = process.argv.slice(2);
const arg = (name) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};
const APPLY = args.includes('--apply');
const shopId = arg('--shop');
const uid = arg('--uid');
if (!shopId) {
  console.error('usage: --shop <shopId> [--uid <uid> [--apply]]');
  process.exit(2);
}

(async () => {
  const token = await getAccessToken();
  const shop = await get(token, `shops/${shopId}`);
  if (!shop) throw new Error('no such shop');
  const members = await list(token, `shops/${shopId}/members`);
  const auth = await authLookup(token, members.map((m) => m.id));

  console.log(`Shop ${shop.name} (owner ${shop.ownerUid})`);
  for (const m of members) {
    const a = auth[m.id] || {};
    console.log(
      `  ${m.id}  ${m.role || '-'}  ${m.approvalStatus || '-'}  ` +
        `"${m.displayName || ''}"  login ${a.email ? a.email.split('@')[0] : '(no auth user)'}  ` +
        `lastSignIn ${when(a.lastLoginAt)}  lastActive ${a.lastRefreshAt || '-'}`,
    );
  }
  if (!uid) return;

  if (uid === shop.ownerUid) throw new Error('refusing to delete the shop owner');
  const member = members.find((m) => m.id === uid);
  if (!member) throw new Error('not a member of this shop');
  const user = await get(token, `users/${uid}`);
  if (user && user.shopId && user.shopId !== shopId) {
    throw new Error('user belongs to another shop');
  }

  const steps = [
    ['member doc', () => remove(token, `shops/${shopId}/members/${uid}`)],
    ['user doc', () => (user ? remove(token, `users/${uid}`) : null)],
    ['auth user', () => (auth[uid] ? authDelete(token, uid) : null)],
  ];
  console.log(`\nDelete "${member.displayName}" (${uid}):`);
  for (const [label, run] of steps) {
    console.log(`  ${APPLY ? 'delete' : 'would delete'} ${label}`);
    if (APPLY) await run();
  }
  if (!APPLY) console.log('Dry run. Re-run with --apply to delete.');
})().catch((e) => {
  console.error(e.message);
  process.exit(1);
});
