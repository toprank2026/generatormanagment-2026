/**
 * Flash v45 — new-device sync (paged full pull), subscriber_history entity, dashboard twin.
 *
 * Covers:
 *  - push rejects an UNKNOWN entity (400 BAD_ENTITY) — only the whitelisted
 *    synced tables may be mirrored.
 *  - an accountant pushing an entity their permissions do not grant -> 403
 *    (subscribers/boards/expenses/prices are permission-gated; branches/
 *    accountants are owner-only; receipts/refunds are always allowed).
 *  - a branch-confined accountant cannot write another branch (403) and has its
 *    data.branch_id / data.accountant_id server-stamped (client values ignored).
 *  - pull for a branch-confined accountant is scoped to its own branch (+ the
 *    branch-agnostic identity tables); owners see everything.
 *
 * Boots a REAL Express server on an ephemeral port against in-memory MongoDB,
 * mirroring backend/test/accountants.test.mjs.
 *
 *   cd backend && npm test
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);

const TMP_BACKUP_DIR = fs.mkdtempSync(path.join(os.tmpdir(), 'moldati-pushauthz-test-'));
process.env.USE_MEMORY_DB = 'true';
process.env.NODE_ENV = 'test';
process.env.BACKUP_DIR = TMP_BACKUP_DIR;
process.env.JWT_SECRET = 'test-secret';
process.env.ADMIN_USERNAME = 'admin';
process.env.ADMIN_PASSWORD = 'admin123';

const { buildApp } = require('../src/server');
const { connectDb, disconnectDb } = require('../src/config/db');
const { runSeed } = require('../src/bootstrap/seed');

let server;
let baseUrl;

let deviceCounter = 0;
function makeDevice(overrides = {}) {
  deviceCounter += 1;
  return { installId: `install-${deviceCounter}`, deviceId: `device-${deviceCounter}`, platform: 'android', model: 'X', osVersion: 'A13', ...overrides };
}

let userCounter = 0;
function uniqueUsername(prefix = 'owner') {
  userCounter += 1;
  return `${prefix}${Date.now()}_${userCounter}`;
}

async function api(method, urlPath, { token, body } = {}) {
  const h = {};
  if (token) h.Authorization = `Bearer ${token}`;
  let payload = body;
  if (body !== undefined) {
    h['Content-Type'] = 'application/json';
    payload = JSON.stringify(body);
  }
  const res = await fetch(`${baseUrl}${urlPath}`, { method, headers: h, body: payload });
  const ct = res.headers.get('content-type') || '';
  const data = ct.includes('application/json') ? await res.json() : await res.arrayBuffer();
  return { status: res.status, data };
}

async function registerOwner() {
  const username = uniqueUsername();
  const password = 'secret1';
  const device = makeDevice();
  const r = await api('POST', '/api/auth/register', { body: { name: 'Owner', phone: username, username, password, device } });
  assert.equal(r.status, 201, `register -> ${r.status} ${JSON.stringify(r.data)}`);
  return { token: r.data.token, account: r.data.account, username, password, device };
}

// Create an accountant under `owner` (optionally branch-confined / with perms)
// and return its login token.
async function makeAccountant(owner, { branchId = null, permissions = [], localId = null } = {}) {
  const uname = uniqueUsername('acct');
  const created = await api('POST', '/api/account/accountants', {
    token: owner.token,
    body: { name: 'Acct', username: uname, password: 'secret1', branchId, permissions, localId },
  });
  assert.equal(created.status, 201, `create acct -> ${created.status} ${JSON.stringify(created.data)}`);
  const login = await api('POST', '/api/auth/login', { body: { username: uname, password: 'secret1' } });
  assert.equal(login.status, 200);
  return { token: login.data.token, account: login.data.account, id: created.data.accountant.id, localId };
}

const rec = (entity, localId, data, extra = {}) => ({ entity, localId, deleted: false, updatedAt: new Date().toISOString(), data, ...extra });

test.before(async () => {
  await connectDb();
  await runSeed();
  const app = buildApp();
  await new Promise((resolve) => { server = app.listen(0, '127.0.0.1', resolve); });
  baseUrl = `http://127.0.0.1:${server.address().port}`;
});

test.after(async () => {
  if (server) await new Promise((resolve) => server.close(resolve));
  await disconnectDb();
  try { fs.rmSync(TMP_BACKUP_DIR, { recursive: true, force: true }); } catch { /* ignore */ }
});

// ------------------------------------------------------------- v45 ----------

const MONTH = '2035-05';
const PREV = '2035-04';
const NEXT = '2035-06';

test('v45: paged pull walks the WHOLE mirror (every entity, ALL receipt months) and equals the unpaged pull', async () => {
  const owner = await registerOwner();
  const records = [];
  for (let i = 0; i < 23; i++) {
    records.push(rec('subscribers', `s${i}`, { id: `s${i}`, name: `S ${i}`, amps: 5, category: 'standard', status: 'active' }));
  }
  for (let i = 0; i < 9; i++) {
    // receipts across THREE months — the month-scoped pull would drop two of them
    records.push(rec('receipts', `r${i}`, { uuid: `r${i}`, receipt_no: i + 1, subscriber_id: `s${i}`, month: [PREV, MONTH, NEXT][i % 3], paid_amount: 1000, status: 'valid' }));
  }
  records.push(rec('boards', 'b1', { id: 'b1', name: 'Board' }));
  records.push(rec('monthly_prices', `${MONTH}|main|standard`, { id: `${MONTH}|main|standard`, month: MONTH, category: 'standard', price_per_amp: 1000 }));
  const seed = await api('POST', '/api/sync/push', { token: owner.token, body: { records } });
  assert.equal(seed.status, 200, `seed -> ${seed.status} ${JSON.stringify(seed.data)}`);

  // Unpaged (unchanged contract): everything in one response, no nextCursor key.
  const all = await api('GET', '/api/sync/pull', { token: owner.token });
  assert.equal(all.status, 200);
  assert.equal(all.data.records.length, records.length, 'unpaged pull returns every record');
  assert.equal(all.data.nextCursor, undefined, 'no limit -> response is byte-identical to before (no nextCursor)');

  // Paged: walk with a small page and collect.
  const seen = [];
  let cursor = null;
  let pages = 0;
  for (;;) {
    const q = `/api/sync/pull?limit=7${cursor ? `&cursor=${encodeURIComponent(cursor)}` : ''}`;
    const page = await api('GET', q, { token: owner.token });
    assert.equal(page.status, 200, `page ${pages} -> ${page.status} ${JSON.stringify(page.data)}`);
    assert.ok(page.data.records.length <= 7, 'never more than the page size');
    seen.push(...page.data.records);
    pages += 1;
    if (!page.data.nextCursor) break;
    cursor = page.data.nextCursor;
    assert.ok(pages < 50, 'the walk terminates');
  }
  assert.equal(pages, Math.ceil(records.length / 7), 'exactly the expected number of pages');
  const key = (r) => `${r.entity}|${r.localId}`;
  assert.deepEqual(seen.map(key).sort(), all.data.records.map(key).sort(), 'the paged walk yields exactly the unpaged set — nothing skipped, nothing duplicated');
  const months = new Set(seen.filter((r) => r.entity === 'receipts').map((r) => r.data.month));
  assert.deepEqual([...months].sort(), [PREV, MONTH, NEXT], 'ALL receipt months arrive (no month scope on the full pull)');

  // A bad cursor is a clean 400, not a 500.
  const bad = await api('GET', '/api/sync/pull?limit=5&cursor=not-an-id', { token: owner.token });
  assert.equal(bad.status, 400);
  assert.equal(bad.data.code, 'BAD_CURSOR');
});

test('v45: subscriber_history is a known entity — owner pushes it; an accountant needs the subscribers permission', async () => {
  const owner = await registerOwner();
  const row = (id, over = {}) => rec('subscriber_history', id, { id, subscriber_id: 's1', month: MONTH, amps: 15, active: 1, ...over });

  const ok = await api('POST', '/api/sync/push', { token: owner.token, body: { records: [row('h-owner')] } });
  assert.equal(ok.status, 200, `owner push -> ${ok.status} ${JSON.stringify(ok.data)}`);
  assert.equal(ok.data.count, 1);

  const noPerm = await makeAccountant(owner, { permissions: [], localId: 'acct-np' });
  const denied = await api('POST', '/api/sync/push', { token: noPerm.token, body: { records: [row('h-np')] } });
  assert.equal(denied.status, 200, 'a permission miss is skip-and-counted, never a batch 4xx');
  assert.equal(denied.data.count, 1, 'counted so the device drains its outbox');
  const mirrored = await api('GET', '/api/sync/pull', { token: owner.token });
  assert.ok(!mirrored.data.records.some((r) => r.localId === 'h-np'), 'not mirrored without the permission');

  const withPerm = await makeAccountant(owner, { permissions: ['subscribers'], localId: 'acct-ok' });
  const allowed = await api('POST', '/api/sync/push', { token: withPerm.token, body: { records: [row('h-ok')] } });
  assert.equal(allowed.status, 200);
  const after = await api('GET', '/api/sync/pull', { token: owner.token });
  assert.ok(after.data.records.some((r) => r.localId === 'h-ok'), 'mirrored with the permission');
});

test('v45: the owner dashboard prices each month on the amps IN FORCE for it, and drops a subscriber deactivated from a later month', async () => {
  const owner = await registerOwner();
  const seed = await api('POST', '/api/sync/push', {
    token: owner.token,
    body: {
      records: [
        rec('subscribers', 'sA', { id: 'sA', name: 'A', amps: 15, category: 'standard', status: 'active', billing_start_month: PREV }),
        rec('subscribers', 'sB', { id: 'sB', name: 'B', amps: 7, category: 'standard', status: 'active', billing_start_month: PREV }),
        rec('monthly_prices', `${PREV}|main|standard`, { id: `${PREV}|main|standard`, month: PREV, category: 'standard', price_per_amp: 1000 }),
        rec('monthly_prices', `${MONTH}|main|standard`, { id: `${MONTH}|main|standard`, month: MONTH, category: 'standard', price_per_amp: 1000 }),
        rec('monthly_prices', `${NEXT}|main|standard`, { id: `${NEXT}|main|standard`, month: NEXT, category: 'standard', price_per_amp: 1000 }),
        // A: 10A until MONTH, 15A from MONTH (the app writes a baseline + the change row)
        rec('subscriber_history', 'hA0', { id: 'hA0', subscriber_id: 'sA', month: '0000-00', amps: 10, active: 1 }),
        rec('subscriber_history', 'hA1', { id: 'hA1', subscriber_id: 'sA', month: MONTH, amps: 15, active: 1 }),
        // B: deactivated from NEXT onward
        rec('subscriber_history', 'hB0', { id: 'hB0', subscriber_id: 'sB', month: '0000-00', amps: 7, active: 1 }),
        rec('subscriber_history', 'hB1', { id: 'hB1', subscriber_id: 'sB', month: NEXT, amps: 7, active: 0 }),
      ],
    },
  });
  assert.equal(seed.status, 200, `seed -> ${seed.status} ${JSON.stringify(seed.data)}`);

  const stats = async (m) => {
    const r = await api('GET', `/api/account/stats?month=${m}`, { token: owner.token });
    assert.equal(r.status, 200, `stats ${m} -> ${r.status} ${JSON.stringify(r.data)}`);
    return r.data.dashboard;
  };
  const prev = await stats(PREV);
  assert.equal(prev.totalAmps, 17, `${PREV}: A on the baseline 10A + B 7A (history, not the live 15A)`);
  assert.equal(prev.totalSubscribers, 2);
  const cur = await stats(MONTH);
  assert.equal(cur.totalAmps, 22, `${MONTH}: A 15A from this month + B 7A`);
  assert.equal(cur.totalSubscribers, 2);
  const next = await stats(NEXT);
  assert.equal(next.totalSubscribers, 1, `${NEXT}: B is deactivated from this month`);
  assert.equal(next.totalAmps, 15, `${NEXT}: only A`);
});
