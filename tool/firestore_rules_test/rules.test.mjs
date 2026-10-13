// Security-rules tests for ../../firestore.rules.
// Run from this folder: `npm install && npm test` (needs Java 11+ for the emulator).
import { after, before, beforeEach, describe, test } from 'node:test';
import { readFileSync } from 'node:fs';
import {
  assertFails,
  assertSucceeds,
  initializeTestEnvironment,
} from '@firebase/rules-unit-testing';
import {
  collection,
  collectionGroup,
  deleteDoc,
  doc,
  getDoc,
  getDocs,
  increment,
  query,
  serverTimestamp,
  setDoc,
  updateDoc,
  where,
  writeBatch,
} from 'firebase/firestore';

const PHONE = (key) => ({ email: `${key}@phone.alex-pos.app` });
const ALICE_KEY = '250781111111';
const BOB_KEY = '250782222222';
const EVE_KEY = '250783333333';

let env;
const db = (uid, token) => env.authenticatedContext(uid, token).firestore();
const alice = () => db('alice', PHONE(ALICE_KEY));
// Same phone as alice, new Firebase uid (returning owner on a new account).
const alice2 = () => db('alice2', PHONE(ALICE_KEY));
const bob = () => db('bob', PHONE(BOB_KEY));
const eve = () => db('eve', PHONE(EVE_KEY));
const admin = () => db('admin', { email: 'admin@example.com' });
const anon = () => env.unauthenticatedContext().firestore();

async function seed(fn) {
  await env.withSecurityRulesDisabled(async (ctx) => fn(ctx.firestore()));
}

const approvedShop = {
  name: 'Alex Shop',
  code: 'ACEGMA',
  ownerUid: 'alice',
  ownerName: 'Alice',
  ownerPhone: '+250781111111',
  ownerPhoneKey: ALICE_KEY,
  approvalStatus: 'approved',
};

async function seedApprovedShop() {
  await seed(async (s) => {
    await setDoc(doc(s, 'admins/admin'), { role: 'admin' });
    await setDoc(doc(s, 'shops/s1'), approvedShop);
    await setDoc(doc(s, 'shops/s1/members/alice'), {
      uid: 'alice',
      role: 'owner',
      approvalStatus: 'approved',
    });
    await setDoc(doc(s, 'shopCodes/ACEGMA'), { shopId: 's1', name: 'Alex Shop' });
    await setDoc(doc(s, 'shops/s1/private/lan'), { key: 'k' });
    await setDoc(doc(s, 'shops/s1/products/p1'), { id: 'p1', stock: 5 });
  });
}

async function seedMember(uid, status, role = 'staff') {
  await seed((s) =>
    setDoc(doc(s, `shops/s1/members/${uid}`), { uid, role, approvalStatus: status }),
  );
}

before(async () => {
  env = await initializeTestEnvironment({
    projectId: 'demo-alex-rules',
    firestore: { rules: readFileSync(new URL('../../firestore.rules', import.meta.url), 'utf8') },
  });
});
after(async () => env?.cleanup());
beforeEach(async () => {
  await env.clearFirestore();
  await seedApprovedShop();
});

describe('users', () => {
  test('self writes profile with the token phone key', async () => {
    await assertSucceeds(setDoc(doc(bob(), 'users/bob'), { phoneKey: BOB_KEY, shopId: 's1' }));
  });
  test('cannot claim another phone key', async () => {
    await assertFails(setDoc(doc(eve(), 'users/eve'), { phoneKey: ALICE_KEY }));
  });
  test('cannot read or write another user', async () => {
    await assertFails(getDoc(doc(eve(), 'users/alice')));
    await assertFails(setDoc(doc(eve(), 'users/alice'), { shopId: 'x' }));
  });
  test('signed-out cannot read anything', async () => {
    await assertFails(getDoc(doc(anon(), 'shopCodes/ACEGMA')));
    await assertFails(getDoc(doc(anon(), 'devices/d1')));
  });
});

describe('shops: creation and ownership', () => {
  test('owner creates shop + owner member + code + pointer in one batch', async () => {
    const d = bob();
    const b = writeBatch(d);
    b.set(doc(d, 'shops/s2'), {
      name: 'Bob Shop',
      code: 'BOBSHP',
      ownerUid: 'bob',
      ownerPhoneKey: BOB_KEY,
      approvalStatus: 'pendingSystemAdmin',
    });
    b.set(doc(d, 'shops/s2/members/bob'), { uid: 'bob', role: 'owner', approvalStatus: 'approved' });
    b.set(doc(d, 'shopCodes/BOBSHP'), { shopId: 's2', name: 'Bob Shop' });
    b.set(doc(d, 'users/bob'), { shopId: 's2', role: 'owner', phoneKey: BOB_KEY });
    await assertSucceeds(b.commit());
  });
  test('cannot create a shop under someone else\'s phone', async () => {
    await assertFails(
      setDoc(doc(eve(), 'shops/s3'), {
        name: 'Fake',
        code: 'FAKE01',
        ownerUid: 'eve',
        ownerPhoneKey: ALICE_KEY,
        approvalStatus: 'pendingSystemAdmin',
      }),
    );
  });
  test('cannot create a pre-approved shop or set admin fields', async () => {
    const base = { name: 'X', code: 'XXXXXX', ownerUid: 'eve', ownerPhoneKey: EVE_KEY };
    await assertFails(setDoc(doc(eve(), 'shops/s3'), { ...base, approvalStatus: 'approved' }));
    await assertFails(
      setDoc(doc(eve(), 'shops/s3'), {
        ...base,
        approvalStatus: 'pendingSystemAdmin',
        licenseExpiresAt: 'forever',
      }),
    );
  });
  test('cannot register a code for a shop you do not own', async () => {
    await assertFails(setDoc(doc(eve(), 'shopCodes/STEAL1'), { shopId: 's1', name: 'x' }));
  });
  test('takeover by a different phone is denied', async () => {
    await assertFails(updateDoc(doc(eve(), 'shops/s1'), { ownerUid: 'eve' }));
    // Even after faking the profile phone key (which itself is denied).
    await seed((s) => setDoc(doc(s, 'users/eve'), { phoneKey: ALICE_KEY }));
    await assertFails(updateDoc(doc(eve(), 'shops/s1'), { ownerUid: 'eve' }));
  });
  test('returning owner with the same phone can re-bind ownerUid only', async () => {
    await assertSucceeds(updateDoc(doc(alice2(), 'shops/s1'), { ownerUid: 'alice2', ownerName: 'A' }));
    await seed((s) => setDoc(doc(s, 'shops/s1'), approvedShop));
    await assertFails(
      updateDoc(doc(alice2(), 'shops/s1'), { ownerUid: 'alice2', approvalStatus: 'approved', code: 'NEW' }),
    );
  });
  test('owner lookup queries are allowed, directory listing is not', async () => {
    await assertSucceeds(getDocs(query(collection(alice(), 'shops'), where('ownerUid', '==', 'alice'))));
    await assertSucceeds(
      getDocs(query(collection(alice2(), 'shops'), where('ownerPhoneKey', '==', ALICE_KEY))),
    );
    await assertFails(
      getDocs(query(collection(eve(), 'shops'), where('ownerPhoneKey', '==', ALICE_KEY))),
    );
    await assertFails(getDocs(collection(eve(), 'shops')));
    await assertFails(getDocs(collection(eve(), 'shopCodes')));
  });
  test('outsiders cannot read a shop; a missing shop reads as not-found', async () => {
    await assertFails(getDoc(doc(eve(), 'shops/s1')));
    await assertSucceeds(getDoc(doc(eve(), 'shops/does-not-exist')));
  });
  test('join-by-code lookup is a direct get', async () => {
    await assertSucceeds(getDoc(doc(eve(), 'shopCodes/ACEGMA')));
  });
  test('approved owner edits name but not admin or identity fields', async () => {
    await assertSucceeds(updateDoc(doc(alice(), 'shops/s1'), { name: 'Alex Shop 2' }));
    await assertFails(updateDoc(doc(alice(), 'shops/s1'), { licenseExpiresAt: 'forever' }));
    await assertFails(updateDoc(doc(alice(), 'shops/s1'), { code: 'NEWCOD' }));
    await assertFails(updateDoc(doc(alice(), 'shops/s1'), { deleted: true }));
  });
  test('owner may delete only a shop that is not approved', async () => {
    await assertFails(deleteDoc(doc(alice(), 'shops/s1')));
    await seed((s) =>
      setDoc(doc(s, 'shops/s2'), { ...approvedShop, approvalStatus: 'rejected' }),
    );
    await assertSucceeds(deleteDoc(doc(alice(), 'shops/s2')));
  });
  test('admin can approve a business', async () => {
    await seed((s) =>
      setDoc(doc(s, 'shops/s2'), { ...approvedShop, approvalStatus: 'pendingSystemAdmin' }),
    );
    await assertFails(updateDoc(doc(alice(), 'shops/s2'), { approvalStatus: 'approved' }));
    await assertSucceeds(updateDoc(doc(admin(), 'shops/s2'), { approvalStatus: 'approved' }));
  });
});

describe('members: join, approve, remove', () => {
  const request = { uid: 'bob', role: 'staff', approvalStatus: 'pendingOwner' };

  test('anyone with the code can request to join an approved shop', async () => {
    await assertSucceeds(setDoc(doc(bob(), 'shops/s1/members/bob'), request));
  });
  test('cannot join as approved, as owner, or with approval fields', async () => {
    await assertFails(setDoc(doc(bob(), 'shops/s1/members/bob'), { ...request, approvalStatus: 'approved' }));
    await assertFails(setDoc(doc(bob(), 'shops/s1/members/bob'), { ...request, role: 'owner' }));
    await assertFails(setDoc(doc(bob(), 'shops/s1/members/bob'), { ...request, approvedBy: 'bob' }));
  });
  test('cannot join a shop awaiting admin approval', async () => {
    await seed((s) => setDoc(doc(s, 'shops/s1'), { ...approvedShop, approvalStatus: 'pendingSystemAdmin' }));
    await assertFails(setDoc(doc(bob(), 'shops/s1/members/bob'), request));
  });
  test('pending staff read their shop and the LAN key but not shop data', async () => {
    await seedMember('bob', 'pendingOwner');
    await assertSucceeds(getDoc(doc(bob(), 'shops/s1')));
    await assertSucceeds(getDoc(doc(bob(), 'shops/s1/private/lan')));
    await assertFails(getDoc(doc(bob(), 'shops/s1/products/p1')));
    await assertFails(setDoc(doc(bob(), 'shops/s1/products/p2'), { id: 'p2' }));
    await assertFails(getDoc(doc(bob(), 'shops/s1/settings/pin')));
  });
  test('outsiders and rejected staff cannot read the LAN key', async () => {
    await assertFails(getDoc(doc(eve(), 'shops/s1/private/lan')));
    await seedMember('bob', 'rejected');
    await assertFails(getDoc(doc(bob(), 'shops/s1/private/lan')));
  });
  test('staff cannot approve themselves or change their role', async () => {
    await seedMember('bob', 'pendingOwner');
    await assertFails(updateDoc(doc(bob(), 'shops/s1/members/bob'), { approvalStatus: 'approved' }));
    await assertFails(updateDoc(doc(bob(), 'shops/s1/members/bob'), { role: 'owner' }));
    await assertSucceeds(updateDoc(doc(bob(), 'shops/s1/members/bob'), { displayName: 'Bob' }));
  });
  test('approved owner approves, rejects and removes staff', async () => {
    await seedMember('bob', 'pendingOwner');
    await assertSucceeds(
      updateDoc(doc(alice(), 'shops/s1/members/bob'), { approvalStatus: 'approved', approvedBy: 'alice' }),
    );
    await assertSucceeds(getDocs(collection(alice(), 'shops/s1/members')));
    await assertSucceeds(deleteDoc(doc(alice(), 'shops/s1/members/bob')));
  });
  test('approved staff cannot approve others', async () => {
    await seedMember('bob', 'approved');
    await seedMember('carl', 'pendingOwner');
    await assertFails(updateDoc(doc(bob(), 'shops/s1/members/carl'), { approvalStatus: 'approved' }));
  });
  test('rejected staff may re-open their request', async () => {
    await seedMember('bob', 'rejected');
    await assertSucceeds(updateDoc(doc(bob(), 'shops/s1/members/bob'), { approvalStatus: 'pendingOwner' }));
  });
  test('removed staff lose access to the shop', async () => {
    await seedMember('bob', 'approved');
    await assertSucceeds(getDoc(doc(bob(), 'shops/s1/products/p1')));
    await deleteDoc(doc(alice(), 'shops/s1/members/bob'));
    await assertFails(getDoc(doc(bob(), 'shops/s1')));
    await assertFails(getDoc(doc(bob(), 'shops/s1/products/p1')));
  });
  test('owner repairs their own member doc', async () => {
    await seed((s) => deleteDoc(doc(s, 'shops/s1/members/alice')));
    await assertSucceeds(
      setDoc(doc(alice(), 'shops/s1/members/alice'), { uid: 'alice', role: 'owner', approvalStatus: 'approved' }),
    );
  });
});

describe('shop data, settings, usage', () => {
  beforeEach(async () => seedMember('bob', 'approved'));

  test('approved members sync data with server timestamps; no hard deletes', async () => {
    await assertSucceeds(
      setDoc(doc(bob(), 'shops/s1/sales/x1'), { id: 'x1', cloudUpdatedAt: serverTimestamp() }, { merge: true }),
    );
    await assertSucceeds(
      setDoc(doc(bob(), 'shops/s1/products/p1'), { deleted: true, cloudUpdatedAt: serverTimestamp() }, { merge: true }),
    );
    await assertFails(deleteDoc(doc(bob(), 'shops/s1/products/p1')));
  });
  test('only the owner writes the shop PIN and app settings', async () => {
    await assertFails(setDoc(doc(bob(), 'shops/s1/settings/pin'), { pin: '1111' }));
    await assertFails(setDoc(doc(bob(), 'shops/s1/settings/app'), { tax: {} }));
    await assertSucceeds(setDoc(doc(alice(), 'shops/s1/settings/pin'), { pin: '1234' }));
    await assertSucceeds(getDoc(doc(bob(), 'shops/s1/settings/pin')));
  });
  test('owner creates the LAN key; staff cannot', async () => {
    await seed((s) => deleteDoc(doc(s, 'shops/s1/private/lan')));
    await assertFails(setDoc(doc(bob(), 'shops/s1/private/lan'), { key: 'x' }));
    await assertSucceeds(setDoc(doc(alice(), 'shops/s1/private/lan'), { key: 'k2' }));
    await assertFails(setDoc(doc(alice(), 'shops/s1/private/lan'), { key: 'k3' }));
  });
  test('approved members increment usage; admins read it across shops', async () => {
    await assertSucceeds(
      setDoc(doc(bob(), 'shops/s1/usageDaily/2026-10-13'), { salesCount: increment(1) }, { merge: true }),
    );
    await assertSucceeds(getDocs(collectionGroup(admin(), 'usageDaily')));
    await assertFails(getDocs(collectionGroup(bob(), 'usageDaily')));
  });
  test('pending staff cannot write usage', async () => {
    await seedMember('bob', 'pendingOwner');
    await assertFails(
      setDoc(doc(bob(), 'shops/s1/usageDaily/2026-10-13'), { salesCount: increment(1) }, { merge: true }),
    );
  });
});

describe('devices', () => {
  test('a device reports itself without reading first; a missing doc is readable', async () => {
    await assertSucceeds(getDoc(doc(alice(), 'devices/d1')));
    await assertSucceeds(
      setDoc(doc(alice(), 'devices/d1'), { uid: 'alice', shopId: 's1', lastSeenAt: serverTimestamp() }, { merge: true }),
    );
    await assertSucceeds(getDoc(doc(alice(), 'devices/d1')));
    await assertFails(getDoc(doc(eve(), 'devices/d1')));
  });
  test('devices cannot set or clear their own block', async () => {
    await assertFails(setDoc(doc(alice(), 'devices/d1'), { uid: 'alice', blocked: false }));
    await seed((s) => setDoc(doc(s, 'devices/d1'), { uid: 'alice', blocked: true }));
    await assertFails(updateDoc(doc(alice(), 'devices/d1'), { blocked: false }));
    await assertSucceeds(updateDoc(doc(admin(), 'devices/d1'), { blocked: false }));
  });
  test('a new user on the same install takes the doc over but keeps the block', async () => {
    await seed((s) => setDoc(doc(s, 'devices/d1'), { uid: 'alice', blocked: true }));
    await assertSucceeds(setDoc(doc(bob(), 'devices/d1'), { uid: 'bob', appVersion: '1.0.12' }, { merge: true }));
    await assertFails(setDoc(doc(bob(), 'devices/d1'), { uid: 'bob', blocked: false }, { merge: true }));
  });
  test('legacy docs (ownerUid) stay readable by their owner', async () => {
    await seed((s) => setDoc(doc(s, 'devices/d2'), { ownerUid: 'alice', boundUid: 'alice' }));
    await assertSucceeds(getDoc(doc(alice(), 'devices/d2')));
    await assertFails(getDoc(doc(eve(), 'devices/d2')));
  });
  test('only admins list devices', async () => {
    await assertFails(getDocs(collection(alice(), 'devices')));
    await assertSucceeds(getDocs(collection(admin(), 'devices')));
  });
});
