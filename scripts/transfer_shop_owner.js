/**
 * Makes another member of a shop its owner (the previous owner becomes staff).
 *
 * Run with the Firebase CLI logged in (`firebase login`) as a project
 * owner/editor:
 *
 *   node scripts/transfer_shop_owner.js --shop <shopId> --to <uid>          # dry run
 *   node scripts/transfer_shop_owner.js --shop <shopId> --to <uid> --apply  # write
 *
 * Writes: shops/{shop} ownerUid / ownerPhoneKey / ownerPhone, both members'
 * `role`, and both /users docs' `role`. The new owner must already be a
 * member. The app picks the change up live through its account listeners.
 */
const fs = require('fs');
const os = require('os');

const CLIENT_ID =
  '563584335869-fgrhgmd47bqnekij5i8b5pr03ho849e6.apps.googleusercontent.com';
const CLIENT_SECRET = 'j9iVZfS8kkCEFUPaAeJV0sAi';
const PROJECT = 'alex-pos';
const BASE = `https://firestore.googleapis.com/v1/projects/${PROJECT}/databases/(default)/documents`;

const COUNTRY = '250';
const BINDING_FIELDS = ['ownerUid', 'boundUid', 'boundAt', 'unboundAt'];

/** Mirrors UserAuthService.normalizePhone (lib/services/cloud/user_auth_service.dart). */
function normalizePhone(raw) {
  let d = String(raw || '').replace(/\D/g, '');
  if (!d) return '';
  if (d.startsWith('00')) d = d.slice(2);
  if (d.startsWith('0')) d = COUNTRY + d.slice(1);
  if (d.length === 9 && d.startsWith('7')) d = COUNTRY + d;
  if (d.startsWith(COUNTRY + '0')) d = COUNTRY + d.slice(4);
  return d;
}

const str = (v) => (typeof v === 'string' && v.trim() ? v.trim() : null);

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

async function list(token, path) {
  const docs = [];
  let pageToken = '';
  do {
    const url = `${BASE}/${path}?pageSize=300${
      pageToken ? '&pageToken=' + encodeURIComponent(pageToken) : ''
    }`;
    const r = await fetch(url, { headers: { Authorization: 'Bearer ' + token } });
    const d = await r.json();
    if (d.error) throw new Error(path + ': ' + JSON.stringify(d.error));
    for (const doc of d.documents || []) {
      docs.push({ id: doc.name.split('/').pop(), ...flat(doc.fields) });
    }
    pageToken = d.nextPageToken || '';
  } while (pageToken);
  return docs;
}

/**
 * PATCH with an update mask. Fields named in [mask] but absent from
 * [fields] are deleted. [mustNotExist] makes it a create-only write.
 */
async function patch(token, path, fields, mask, mustNotExist = false) {
  const params = mask.map((m) => `updateMask.fieldPaths=${m}`);
  if (mustNotExist) params.push('currentDocument.exists=false');
  const r = await fetch(`${BASE}/${path}?${params.join('&')}`, {
    method: 'PATCH',
    headers: {
      Authorization: 'Bearer ' + token,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({ fields }),
  });
  const d = await r.json();
  if (d.error) throw new Error('patch ' + path + ': ' + JSON.stringify(d.error));
}

const S = (s) => ({ stringValue: String(s) });


const args = process.argv.slice(2);
const arg = (name) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};
const APPLY = args.includes('--apply');
const shopId = arg('--shop');
const toUid = arg('--to');
if (!shopId || !toUid) {
  console.error('usage: --shop <shopId> --to <uid> [--apply]');
  process.exit(2);
}

async function get(token, path) {
  const r = await fetch(`${BASE}/${path}`, {
    headers: { Authorization: 'Bearer ' + token },
  });
  const d = await r.json();
  if (d.error) throw new Error(path + ': ' + JSON.stringify(d.error));
  return flat(d.fields);
}

(async () => {
  const token = await getAccessToken();
  const shop = await get(token, `shops/${shopId}`);
  const fromUid = shop.ownerUid;
  if (fromUid === toUid) {
    console.log('Already the owner. Nothing to do.');
    return;
  }
  const member = await get(token, `shops/${shopId}/members/${toUid}`);
  const user = await get(token, `users/${toUid}`);
  if (user.shopId !== shopId) throw new Error('new owner belongs to another shop');
  if (member.approvalStatus && member.approvalStatus !== 'approved') {
    throw new Error('new owner is not an approved member');
  }
  const phoneKey = user.phoneKey;
  if (!phoneKey) throw new Error('new owner has no phoneKey');

  const writes = [
    [`shops/${shopId}`, {
      ownerUid: S(toUid),
      ownerPhoneKey: S(phoneKey),
      ownerPhone: S('+' + phoneKey),
    }],
    [`shops/${shopId}/members/${toUid}`, { role: S('owner') }],
    [`users/${toUid}`, { role: S('owner') }],
  ];
  if (fromUid) {
    writes.push([`shops/${shopId}/members/${fromUid}`, { role: S('staff') }]);
    writes.push([`users/${fromUid}`, { role: S('staff') }]);
  }
  console.log(`Shop ${shop.name}: owner ${fromUid} -> ${toUid} (${member.displayName})`);
  for (const [path, fields] of writes) {
    console.log(`  ${APPLY ? 'write' : 'would write'} ${path}: ${Object.keys(fields).join(', ')}`);
    if (APPLY) await patch(token, path, fields, Object.keys(fields));
  }
  if (!APPLY) console.log('Dry run. Re-run with --apply to write.');
})().catch((e) => {
  console.error(e.message);
  process.exit(1);
});
