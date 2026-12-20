/**
 * Creates another (approved) shop for an existing owner, optionally with
 * staff accounts that are approved members of it straight away.
 *
 * Run with the Firebase CLI logged in (`firebase login`) as a project
 * owner/editor:
 *
 *   node scripts/create_owner_shop.js --owner <uid> --name "Alex 2" \
 *     --staff "+2630788122861:Mai Mhofu" --copy-settings-from <shopId>          # dry run
 *   node scripts/create_owner_shop.js ... --apply                               # write
 *
 * Writes (create-only, so nothing existing is overwritten):
 *   shops/{new}                    name, code, the owner's uid/name/phone, approved
 *   shopCodes/{CODE}               {shopId, name}
 *   shops/{new}/members/{owner}    approved owner
 *   per staff phone: a Firebase Auth account (`<phoneKey>@phone.alex-pos.app`)
 *     with a generated password (printed once), /users/{uid} pointing at the
 *     new shop, and an approved staff member doc. A phone that already has
 *     an account is refused (move it with the app instead).
 *   --copy-settings-from: settings/app (receipt header renamed to the new
 *     shop) and settings/pin (the PIN and the staff settings, no per-phone
 *     entries) of that shop.
 *
 * The owner keeps their current shop; the app (1.0.36+) shows a shop switch
 * in Settings for owners of more than one shop.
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
const CODE_ALPHABET = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
const ID_ALPHABET =
  'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
const PASSWORD_ALPHABET = 'abcdefghjkmnpqrstuvwxyz23456789';
// Dial codes the app's sign-in screen offers (lib/config/phone_countries.dart);
// a trunk 0 typed after one of them is dropped, as the app does.
const DIAL_CODES = ['250', '263', '256', '254', '255', '257', '243', '260', '265', '258', '27', '267'];

/** Mirrors UserAuthService.normalizePhone for numbers typed with a `+`. */
function normalizePhone(raw) {
  const international = String(raw).trim().startsWith('+');
  let d = String(raw || '').replace(/\D/g, '');
  if (d.startsWith('00')) d = d.slice(2);
  else if (!international) throw new Error(`type ${raw} with its country code (+...)`);
  for (const code of DIAL_CODES) {
    if (d.startsWith(code + '0')) {
      d = code + d.slice(code.length + 1);
      break;
    }
  }
  return d;
}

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

/** Raw Firestore doc (typed fields) or null when it does not exist. */
async function getRaw(path) {
  const r = await fetch(`${BASE}/${path}`, { headers: headers() });
  const d = await r.json();
  if (d.error && d.error.status === 'NOT_FOUND') return null;
  if (d.error) throw new Error(path + ': ' + JSON.stringify(d.error));
  return d.fields || {};
}

/** Create-only write of typed [fields]. */
async function create(path, fields) {
  const r = await fetch(`${BASE}/${path}?currentDocument.exists=false`, {
    method: 'PATCH',
    headers: headers(),
    body: JSON.stringify({ fields }),
  });
  const d = await r.json();
  if (d.error) throw new Error('create ' + path + ': ' + JSON.stringify(d.error));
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
const M = (fields) => ({ mapValue: { fields } });

const args = process.argv.slice(2);
const arg = (name) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};
const argAll = (name) =>
  args.flatMap((a, i) => (a === name && args[i + 1] ? [args[i + 1]] : []));
const APPLY = args.includes('--apply');
const ownerUid = arg('--owner');
const shopName = (arg('--name') || '').trim();
const copyFrom = arg('--copy-settings-from');
const staff = argAll('--staff').map((s) => {
  const i = s.indexOf(':');
  if (i < 0) throw new Error(`--staff "${s}": use "+<phone>:<name>"`);
  const phoneKey = normalizePhone(s.slice(0, i));
  return { phoneKey, phone: '+' + phoneKey, name: s.slice(i + 1).trim() };
});
if (!ownerUid || !shopName) {
  console.error('usage: --owner <uid> --name <shop name> [--staff "+phone:Name"]... '
    + '[--copy-settings-from <shopId>] [--apply]');
  process.exit(2);
}

(async () => {
  TOKEN = await getAccessToken();
  const owner = await getRaw(`users/${ownerUid}`);
  if (!owner) throw new Error('owner has no /users doc');
  const ownerPhoneKey = owner.phoneKey && owner.phoneKey.stringValue;
  if (!ownerPhoneKey) throw new Error('owner has no phoneKey');
  const ownerName =
    (owner.displayName && owner.displayName.stringValue) || 'Owner';
  const ownerPhone = '+' + ownerPhoneKey;

  let code = null;
  for (let i = 0; i < 10 && !code; i++) {
    const candidate = pick(CODE_ALPHABET, 6);
    if (!(await getRaw(`shopCodes/${candidate}`))) code = candidate;
  }
  if (!code) throw new Error('could not reserve a shop code');
  const shopId = pick(ID_ALPHABET, 20);

  for (const s of staff) {
    const found = await authCall('accounts:lookup', {
      email: [`${s.phoneKey}@${EMAIL_DOMAIN}`],
    });
    if (found.users && found.users.length) {
      throw new Error(`${s.phone} already has an account (${found.users[0].localId})`);
    }
  }

  let app = null;
  let pin = null;
  if (copyFrom) {
    app = await getRaw(`shops/${copyFrom}/settings/app`);
    pin = await getRaw(`shops/${copyFrom}/settings/pin`);
  }

  const nameForOwner = arg('--owner-name') || ownerName;
  console.log(`Shop "${shopName}" (${shopId}), code ${code}`);
  console.log(`  owner ${nameForOwner} ${ownerPhone} (${ownerUid})`);
  for (const s of staff) console.log(`  staff ${s.name} ${s.phone}`);
  if (copyFrom) {
    console.log(`  settings from ${copyFrom}: app ${app ? 'yes' : 'none'}, pin ${pin ? 'yes' : 'none'}`);
  }
  if (!APPLY) {
    console.log('Dry run. Re-run with --apply to write.');
    return;
  }

  const now = new Date();
  const iso = now.toISOString();
  await create(`shops/${shopId}`, {
    name: S(shopName),
    code: S(code),
    ownerUid: S(ownerUid),
    ownerName: S(nameForOwner),
    ownerPhone: S(ownerPhone),
    ownerPhoneKey: S(ownerPhoneKey),
    businessPhone: S(ownerPhone),
    createdAt: S(iso),
    approvalStatus: S('approved'),
    approvalRequestedAt: S(iso),
    approvedAt: S(iso),
    approvedBy: S('create_owner_shop.js'),
  });
  await create(`shopCodes/${code}`, { shopId: S(shopId), name: S(shopName) });
  await create(`shops/${shopId}/members/${ownerUid}`, {
    uid: S(ownerUid),
    role: S('owner'),
    displayName: S(nameForOwner),
    phone: S(ownerPhone),
    joinedAt: S(iso),
    approvalStatus: S('approved'),
    approvedAt: S(iso),
  });
  console.log('  wrote shop, shop code and owner member');

  for (const s of staff) {
    const password = pick(PASSWORD_ALPHABET, 8);
    const user = await authCall('accounts', {
      email: `${s.phoneKey}@${EMAIL_DOMAIN}`,
      password,
      displayName: s.name,
    });
    const uid = user.localId;
    await create(`users/${uid}`, {
      phone: S(s.phone),
      phoneKey: S(s.phoneKey),
      displayName: S(s.name),
      role: S('staff'),
      shopId: S(shopId),
      createdAt: T(now),
      updatedAt: T(now),
    });
    await create(`shops/${shopId}/members/${uid}`, {
      uid: S(uid),
      role: S('staff'),
      displayName: S(s.name),
      phone: S(s.phone),
      joinedAt: S(iso),
      approvalStatus: S('approved'),
      approvalRequestedAt: S(iso),
      approvedAt: S(iso),
      approvedBy: S(ownerUid),
    });
    console.log(`  staff ${s.name}: account ${uid}, password ${password}`);
  }

  if (app) {
    const receipt = app.receipt && app.receipt.mapValue
      ? { ...app.receipt.mapValue.fields, shopName: S(shopName) }
      : { shopName: S(shopName) };
    await create(`shops/${shopId}/settings/app`, {
      ...app,
      receipt: M(receipt),
      updatedAt: S(iso.replace('Z', '')),
      cloudUpdatedAt: T(now),
    });
    console.log('  copied settings/app');
  }
  if (pin && pin.pin) {
    await create(`shops/${shopId}/settings/pin`, {
      pin: pin.pin,
      ...(pin.preferences ? { preferences: pin.preferences } : {}),
      devices: M({}),
      updatedAt: T(now),
    });
    console.log('  copied settings/pin (PIN and staff settings)');
  }
  console.log('Done.');
})().catch((e) => {
  console.error(e.message);
  process.exit(1);
});
