/**
 * Idempotent account / device migration for the simplified account model.
 *
 * Run with the Firebase CLI logged in (`firebase login`) as a project
 * owner/editor. Safe to re-run: a second run reports nothing to change.
 *
 *   node scripts/migrate_accounts.js           # dry run (report only)
 *   node scripts/migrate_accounts.js --apply   # write the changes
 *
 * What it does (non-deleted shops only):
 *   1. /shopCodes/{CODE} -> {shopId, name} for every shop (join-by-code).
 *   2. shops.ownerPhoneKey: the owner's /users phoneKey (their Auth email
 *      prefix) when known; otherwise a MISSING key is filled from the
 *      shop's ownerPhone normalized like UserAuthService.normalizePhone (an
 *      existing key is never replaced by a guess). Lets an owner claim.
 *   3. /users/{uid}.shopId + role for owners and members that have a
 *      /users doc but no pointer (approved beats pending; rejected skipped).
 *   4. /devices/*: binding fields -> `uid` (uid || boundUid || ownerUid),
 *      then deletes ownerUid / boundUid / boundAt / unboundAt.
 *   5. Reports duplicates: shops sharing an ownerPhoneKey or a code, and
 *      users who are members of more than one shop.
 *
 * Reads: one list per top-level collection (shops, users, shopCodes,
 * devices) plus one members list per live shop.
 */
const fs = require('fs');
const os = require('os');

const CLIENT_ID =
  '563584335869-fgrhgmd47bqnekij5i8b5pr03ho849e6.apps.googleusercontent.com';
const CLIENT_SECRET = 'j9iVZfS8kkCEFUPaAeJV0sAi';
const PROJECT = 'alex-pos';
const BASE = `https://firestore.googleapis.com/v1/projects/${PROJECT}/databases/(default)/documents`;

const APPLY = process.argv.includes('--apply');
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

const writes = [];
function plan(desc, fn) {
  writes.push({ desc, fn });
  console.log((APPLY ? 'WRITE  ' : 'PLAN   ') + desc);
}

const STATUS_RANK = { approved: 0, pendingSystemAdmin: 1, pendingOwner: 1 };
const rank = (status) => STATUS_RANK[status || 'approved'] ?? 2;

(async () => {
  const token = await getAccessToken();
  const [shopsAll, users, codes, devices] = await Promise.all([
    list(token, 'shops'),
    list(token, 'users'),
    list(token, 'shopCodes'),
    list(token, 'devices'),
  ]);
  const shops = shopsAll.filter((s) => s.deleted !== true);
  const usersById = new Map(users.map((u) => [u.id, u]));
  const codesById = new Map(codes.map((c) => [c.id, c]));

  console.log(`Mode: ${APPLY ? 'APPLY' : 'DRY RUN'}`);
  console.log(
    `Shops: ${shopsAll.length} (${shops.length} live), users: ${users.length}, ` +
      `shopCodes: ${codes.length}, devices: ${devices.length}\n`,
  );

  // uid -> best {shopId, role, rank} pointer candidate; uid -> shop ids.
  const pointerFor = new Map();
  const memberships = new Map();
  const offer = (uid, shopId, role, r) => {
    const cur = pointerFor.get(uid);
    if (!cur || r < cur.rank) pointerFor.set(uid, { shopId, role, rank: r });
  };

  const byPhoneKey = new Map();
  const byCode = new Map();

  for (const s of shops) {
    // 1. /shopCodes/{CODE}
    const code = (str(s.code) || '').toUpperCase();
    if (!code) {
      console.log(`WARN   shop ${s.id} "${s.name}" has no code`);
    } else {
      (byCode.get(code) || byCode.set(code, []).get(code)).push(s.id);
      const existing = codesById.get(code);
      if (!existing) {
        plan(`shopCodes/${code} = {shopId: ${s.id}, name: "${s.name}"}`, () =>
          patch(
            token,
            `shopCodes/${code}`,
            { shopId: S(s.id), name: S(s.name || 'Business') },
            ['shopId', 'name'],
            true,
          ),
        );
        codesById.set(code, { id: code, shopId: s.id, name: s.name });
      } else if (existing.shopId !== s.id) {
        console.log(
          `CONFLICT shopCodes/${code} -> ${existing.shopId}, but shop ${s.id} also uses it`,
        );
      } else if ((existing.name || '') !== (s.name || '')) {
        plan(`shopCodes/${code}.name = "${s.name}"`, () =>
          patch(token, `shopCodes/${code}`, { name: S(s.name || 'Business') }, [
            'name',
          ]),
        );
      }
    }

    // 2. ownerPhoneKey
    // The owner's real login key (their /users phoneKey = Auth email prefix)
    // always wins. Otherwise only FILL a missing key: an existing key may be
    // in the old normalization the owner actually logs in with.
    const owner = usersById.get(s.ownerUid);
    const ownerKey = str(owner && owner.phoneKey);
    const key =
      ownerKey ||
      str(s.ownerPhoneKey) ||
      normalizePhone(s.ownerPhone || s.businessPhone || '');
    if (key && s.ownerPhoneKey !== key) {
      plan(`shops/${s.id}.ownerPhoneKey = ${key} (was ${s.ownerPhoneKey || '-'})`, () =>
        patch(token, `shops/${s.id}`, { ownerPhoneKey: S(key) }, ['ownerPhoneKey']),
      );
    }
    if (key) (byPhoneKey.get(key) || byPhoneKey.set(key, []).get(key)).push(s);

    // 3. pointer candidates
    if (s.ownerUid) offer(s.ownerUid, s.id, 'owner', rank(s.approvalStatus));
    const members = await list(token, `shops/${s.id}/members`);
    for (const m of members) {
      const status = m.approvalStatus || 'approved';
      if (status === 'rejected') continue;
      (memberships.get(m.id) || memberships.set(m.id, []).get(m.id)).push(s.id);
      if (m.id !== s.ownerUid) offer(m.id, s.id, m.role || 'staff', rank(status));
    }
  }

  for (const [uid, p] of pointerFor) {
    const u = usersById.get(uid);
    if (!u) continue; // stale (e.g. old anonymous) uid: claimed in-app by phone
    if (str(u.shopId)) continue;
    plan(`users/${uid}.shopId = ${p.shopId}, role = ${p.role}`, () =>
      patch(token, `users/${uid}`, { shopId: S(p.shopId), role: S(p.role) }, [
        'shopId',
        'role',
      ]),
    );
  }

  // 4. devices: binding fields -> uid
  for (const d of devices) {
    if (!BINDING_FIELDS.some((f) => f in d)) continue;
    const uid = str(d.uid) || str(d.boundUid) || str(d.ownerUid);
    const fields = uid && !str(d.uid) ? { uid: S(uid) } : {};
    const mask = uid && !str(d.uid) ? ['uid', ...BINDING_FIELDS] : BINDING_FIELDS;
    plan(
      `devices/${d.id}: ${uid ? 'uid = ' + uid + ', ' : ''}delete ${BINDING_FIELDS.join('/')}`,
      () => patch(token, `devices/${d.id}`, fields, mask),
    );
  }

  // 5. duplicates (report only)
  console.log('\nDuplicates:');
  let dupes = 0;
  for (const [key, group] of byPhoneKey) {
    if (group.length < 2) continue;
    dupes++;
    console.log(
      `  phone ${key}: ` +
        group.map((s) => `${s.id} "${s.name}" (${s.approvalStatus || 'approved'})`).join(', '),
    );
  }
  for (const [code, ids] of byCode) {
    if (ids.length < 2) continue;
    dupes++;
    console.log(`  code ${code}: shops ${ids.join(', ')}`);
  }
  for (const [uid, ids] of memberships) {
    if (ids.length < 2) continue;
    dupes++;
    console.log(`  user ${uid} is a member of ${ids.join(', ')}`);
  }
  if (!dupes) console.log('  none');

  console.log(`\n${writes.length} write(s) ${APPLY ? 'to apply' : 'planned'}.`);
  if (!APPLY) {
    console.log('Dry run only. Re-run with --apply to write.');
    return;
  }
  let failed = 0;
  for (const w of writes) {
    try {
      await w.fn();
    } catch (e) {
      failed++;
      console.error('FAILED ' + w.desc + ': ' + e.message);
    }
  }
  console.log(`Done. ${writes.length - failed} applied, ${failed} failed.`);
})().catch((e) => {
  console.error('ERROR:', e.message);
  process.exit(1);
});
