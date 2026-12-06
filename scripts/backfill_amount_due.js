/**
 * One-time backfill of `amountDue` on cloud sale docs.
 *
 * App versions before the delta cloud sync uploaded sales without the
 * `amountDue` field. A new device's first sync loads sales older than the
 * local retention window only through `where('amountDue', '>', 0)`, so an
 * old unpaid sale without the field never reaches it. This sets the field
 * on those docs, computed exactly like the app (lib/models/sale.dart):
 *
 *   amountPaid = doc.amountPaid ?? doc.total
 *   amountDue  = max(0, total - amountPaid)
 *
 * Only `amountDue` is written (update mask), `cloudUpdatedAt` is left alone
 * so devices do not re-download the docs. Docs that would get 0 are skipped
 * (a missing field already reads as "paid" for that query) to save quota;
 * tombstones (`deleted: true`) and docs without a numeric `total` too.
 *
 * Run with the Firebase CLI logged in (`firebase login`) as a project
 * owner/editor. Idempotent: a second run finds nothing to change.
 *
 *   node scripts/backfill_amount_due.js           # dry run (report only)
 *   node scripts/backfill_amount_due.js --apply   # write the changes
 *
 * Reads: one list of shops plus every sale doc of every live shop (only the
 * total / amountPaid / amountDue / deleted fields are fetched).
 */
const fs = require('fs');
const os = require('os');

const CLIENT_ID =
  '563584335869-fgrhgmd47bqnekij5i8b5pr03ho849e6.apps.googleusercontent.com';
const CLIENT_SECRET = 'j9iVZfS8kkCEFUPaAeJV0sAi';
const PROJECT = 'alex-pos';
const BASE = `https://firestore.googleapis.com/v1/projects/${PROJECT}/databases/(default)/documents`;

const APPLY = process.argv.includes('--apply');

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
  if (v == null) return undefined;
  if ('nullValue' in v) return null;
  if ('stringValue' in v) return v.stringValue;
  if ('integerValue' in v) return Number(v.integerValue);
  if ('doubleValue' in v) return v.doubleValue;
  if ('booleanValue' in v) return v.booleanValue;
  if ('timestampValue' in v) return v.timestampValue;
  return undefined;
}

/** Lists [path] (a collection), fetching only [fields]. */
async function list(token, path, fields) {
  const docs = [];
  let pageToken = '';
  const mask = fields.map((f) => `mask.fieldPaths=${f}`).join('&');
  do {
    const url = `${BASE}/${path}?pageSize=300&${mask}${
      pageToken ? '&pageToken=' + encodeURIComponent(pageToken) : ''
    }`;
    const r = await fetch(url, { headers: { Authorization: 'Bearer ' + token } });
    const d = await r.json();
    if (d.error) throw new Error(path + ': ' + JSON.stringify(d.error));
    for (const doc of d.documents || []) {
      const f = doc.fields || {};
      const o = { id: doc.name.split('/').pop() };
      for (const k of fields) if (k in f) o[k] = val(f[k]);
      docs.push(o);
    }
    pageToken = d.nextPageToken || '';
  } while (pageToken);
  return docs;
}

/** Writes only `amountDue` (the doc must exist). */
async function patchAmountDue(token, path, amountDue) {
  const url =
    `${BASE}/${path}?updateMask.fieldPaths=amountDue` +
    '&currentDocument.exists=true';
  const r = await fetch(url, {
    method: 'PATCH',
    headers: {
      Authorization: 'Bearer ' + token,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({ fields: { amountDue: { doubleValue: amountDue } } }),
  });
  const d = await r.json();
  if (d.error) throw new Error('patch ' + path + ': ' + JSON.stringify(d.error));
}

/** Mirrors Sale.amountDue (lib/models/sale.dart). */
function amountDueOf(sale) {
  const total = sale.total;
  const paid = typeof sale.amountPaid === 'number' ? sale.amountPaid : total;
  const due = total - paid;
  return due > 0 ? due : 0;
}

(async () => {
  const token = await getAccessToken();
  const shops = (await list(token, 'shops', ['name', 'deleted'])).filter(
    (s) => s.deleted !== true,
  );
  console.log(`Mode: ${APPLY ? 'APPLY' : 'DRY RUN'}`);
  console.log(`Live shops: ${shops.length}\n`);

  const writes = [];
  let scanned = 0;
  let missing = 0;
  let paidSkipped = 0;
  let malformed = 0;
  for (const shop of shops) {
    const sales = await list(token, `shops/${shop.id}/sales`, [
      'total',
      'amountPaid',
      'amountDue',
      'deleted',
    ]);
    scanned += sales.length;
    let shopWrites = 0;
    for (const sale of sales) {
      if (sale.deleted === true || 'amountDue' in sale) continue;
      missing++;
      if (typeof sale.total !== 'number') {
        malformed++;
        continue;
      }
      const due = amountDueOf(sale);
      if (!(due > 0)) {
        paidSkipped++;
        continue;
      }
      shopWrites++;
      const path = `shops/${shop.id}/sales/${sale.id}`;
      writes.push({ path, due });
      console.log(`${APPLY ? 'WRITE ' : 'PLAN  '} ${path}.amountDue = ${due}`);
    }
    console.log(
      `shop ${shop.id} "${shop.name || ''}": ${sales.length} sales, ` +
        `${shopWrites} unpaid without amountDue`,
    );
  }

  console.log(
    `\nScanned ${scanned} sale docs; ${missing} lack amountDue ` +
      `(${writes.length} unpaid, ${paidSkipped} paid skipped, ` +
      `${malformed} without a numeric total).`,
  );
  if (!APPLY) {
    console.log('Dry run only. Re-run with --apply to write.');
    return;
  }
  let failed = 0;
  for (const w of writes) {
    try {
      await patchAmountDue(token, w.path, w.due);
    } catch (e) {
      failed++;
      console.error('FAILED ' + w.path + ': ' + e.message);
    }
  }
  console.log(`Done. ${writes.length - failed} applied, ${failed} failed.`);
})().catch((e) => {
  console.error('ERROR:', e.message);
  process.exit(1);
});
