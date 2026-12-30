import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import { createHmac } from 'node:crypto';

const shopLoginModule = new URL('../supabase/functions/_shared/shop-player-login.mjs', import.meta.url);
const memberCodeModule = new URL('../supabase/functions/_shared/member-code.mjs', import.meta.url);
const source = fs.readFileSync(new URL('../supabase/functions/admin-api/index.ts', import.meta.url), 'utf8')
  .replace(/^import .*createClient.*;$/m, '')
  .replace('../_shared/shop-player-login.mjs', shopLoginModule.href)
  .replace('../_shared/member-code.mjs', memberCodeModule.href)
  .replace(/^Deno\.serve.*;$/m, '');
const { validateQuery, makeHandler } = await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));
const base = { table: 'users', columns: 'uid,role', filters: [], orders: [] };

test('player links use a common LIFF and preserve only the intended shop context', () => {
  const config = fs.readFileSync(new URL('../config.js', import.meta.url), 'utf8');
  const context = vm.createContext({ URL });
  vm.runInContext(config, context);
  const link = context.playerEntryUrl('SHOP_001', {
    table: 'A & 1', d: '2026-11-12', ref: 'M001-0003', shop: 'SHOP_002', shop_login: '1',
  });
  const url = new URL(link);
  assert.equal(url.origin + url.pathname, 'https://liff.line.me/2012454809-UFGeUGbW');
  assert.deepEqual(Object.fromEntries(url.searchParams), {
    shop: 'SHOP_001', table: 'A & 1', d: '2026-11-12', ref: 'M001-0003',
  });
  for (const shop of ['SHOP_000', 'SHOP_002', 'SHOP_100']) {
    assert.equal(context.playerEntryUrl(shop), url.origin + url.pathname + '?shop=' + shop);
  }
});

test('browser and notifications use the same shop member codes and accept old references', async () => {
  const context = vm.createContext({});
  vm.runInContext(fs.readFileSync(new URL('../config.js', import.meta.url), 'utf8'), context);
  for (const codes of [context, await import(memberCodeModule.href)]) {
    for (const shop of ['000', '001', '002', '005', '1000']) {
      const shopId = 'SHOP_' + shop;
      const currentCode = 'SHOP' + shop + '-M0018';
      const legacyCode = 'M' + (shop === '000' ? '' : shop) + '-0018';
      assert.equal(codes.formatMemberCode(shopId, 'M0018'), currentCode);
      for (const code of [currentCode, legacyCode, 'M0018']) {
        assert.equal(codes.parseMemberCode(shopId, code), 'M0018');
      }
      const otherShop = shop === '005' ? 'SHOP_002' : 'SHOP_005';
      assert.equal(codes.parseMemberCode(otherShop, currentCode), null);
      assert.equal(codes.parseMemberCode(otherShop, legacyCode), null);
    }
    assert.equal(codes.formatMemberCode('SHOP0005', 'M0018'), 'SHOP005-M0018');
  }
});

test('a member found by shop member code can be saved as Admin using their stored LINE UID', async () => {
  const elements = new Map();
  const document = { getElementById(id) {
    if (!elements.has(id)) elements.set(id, { style: {}, addEventListener() {},
      querySelector: () => ({}), classList: { contains: () => true } });
    return elements.get(id);
  } };
  const uid = 'U' + 'a'.repeat(32);
  const queries = [];
  const _supabase = { from(table) {
    const query = { table, filters: [] };
    queries.push(query);
    const chain = {
      select() { return chain; },
      eq(column, value) { query.filters.push([column, value]); return chain; },
      limit() { return { data: [{ uid, member_id: 'M0018', display_name: 'Member', role: 'Customer', status: 'Active' }] }; },
      update(values) { query.role = values.role; return chain; },
      then(resolve) { return Promise.resolve({ data: [{ uid }] }).then(resolve); }
    };
    return chain;
  } };
  const context = vm.createContext({
    document, _supabase, currentShopId: 'SHOP_005', selectedUserIdForManage: '',
    confirm: () => true,
    alert: message => assert.equal(message, 'อัปเดตสิทธิ์สำเร็จ')
  });
  vm.runInContext(fs.readFileSync(new URL('../config.js', import.meta.url), 'utf8'), context);
  const page = fs.readFileSync(new URL('../admin.html', import.meta.url), 'utf8');
  vm.runInContext(page.slice(page.indexOf('    function checkRoleChange()'), page.indexOf('    // คิวรอดำเนินการ')), context);

  for (const shop of ['000', '001', '002', '005']) {
    const shopId = 'SHOP_' + shop;
    const memberCode = 'SHOP' + shop + '-M0018';
    context.currentShopId = shopId;
    queries.length = 0;
    document.getElementById('txtSearchUser').value = memberCode;
    await context.searchUser();
    assert.equal(document.getElementById('uManageId').innerText, memberCode);
    document.getElementById('selChangeRole').value = 'Admin';
    await context.updateUserRole();
    assert.deepEqual(queries, [
      { table: 'users', filters: [['shop_id', shopId], ['member_id', 'M0018']] },
      { table: 'users', filters: [['shop_id', shopId], ['uid', uid]], role: 'Admin' },
    ]);
  }
});

test('only enumerated tables and plain columns are accessible', () => {
  for (const table of ['shops', 'membership_admins', 'auth.users', '__proto__']) assert.throws(() => validateQuery({ ...base, table }, 'Admin', 'SHOP_001'));
  assert.throws(() => validateQuery({ ...base, columns: '*,shops(*)' }, 'Admin', 'SHOP_001'));
  assert.equal(validateQuery({ ...base, columns: '*' }, 'Admin', 'SHOP_001').columns.includes('role'), true);
});
test('cross-shop filters, writes and role escalation are rejected', () => {
  assert.throws(() => validateQuery({ ...base, filters: [{ op: 'eq', column: 'shop_id', value: 'OTHER' }] }, 'Admin', 'SHOP_001'));
  assert.throws(() => validateQuery({ ...base, operation: 'update', filters: [{ op: 'eq', column: 'uid', value: 'victim' }], values: { shop_id: 'OTHER' } }, 'Admin', 'SHOP_001'));
  assert.throws(() => validateQuery({ ...base, operation: 'update', filters: [{ op: 'eq', column: 'uid', value: 'victim' }], values: { role: 'Admin' } }, 'Operator', 'SHOP_001'));
  assert.throws(() => validateQuery(base, 'Backer', 'SHOP_001'));
});
test('writes must have a target and use permitted fields and amounts', () => {
  assert.throws(() => validateQuery({ ...base, operation: 'update', values: { role: 'Admin' } }, 'Admin', 'SHOP_001'));
  const q = { ...base, operation: 'update', filters: [{ op: 'eq', column: 'uid', value: 'target' }] };
  assert.throws(() => validateQuery({ ...q, values: { credit_balance: -1 } }, 'Admin', 'SHOP_001'));
  assert.throws(() => validateQuery({ ...q, values: { display_name: 'not writable' } }, 'Admin', 'SHOP_001'));
  assert.throws(() => validateQuery({ ...q, values: [{ role: 'Admin' }] }, 'Admin', 'SHOP_001'));
  assert.throws(() => validateQuery({ ...q, values: { credit_balance: 100 } }, 'Operator', 'SHOP_001'), /ADMIN_REQUIRED/);
});

function setup({ role = 'Admin', active = true, absent = false, aud = 'channel', exp = Date.now() / 1000 + 60, linked = true, shopStatus = 'active', brokenDb = false, rpc, features = { tables: true, promoters: true } } = {}) {
  const queries = [];
  const env = name => ({ LINE_CHANNEL_ID_ADMIN: 'channel', SUPABASE_URL: 'https://example.supabase.co', SUPABASE_SERVICE_ROLE_KEY: 'server-only', WEB_ORIGIN: 'https://homefriendmassage-boop.github.io' })[name];
  const createDb = () => ({ rpc: (name, args) => name === 'read_shop_plan_features'
    ? Promise.resolve({ data: features })
    : name === 'resolve_shop_staff_line' ? Promise.resolve({ data: args.p_admin_uid }) : rpc?.(name, args), from(table) {
    const record = { table, calls: [] }; queries.push(record);
    const chain = {};
    for (const method of ['select', 'eq', 'neq', 'gte', 'lte', 'like', 'in', 'order', 'limit', 'insert', 'update', 'delete', 'single', 'maybeSingle']) {
      chain[method] = (...args) => { record.calls.push([method, ...args]); return chain; };
    }
    chain.then = (resolve, reject) => {
      let data = [];
      if (queries.length === 1) data = absent ? null : { uid: 'verified-user', shop_id: 'SHOP_001', role, status: active ? 'Active' : 'Inactive' };
      else if (queries.length === 2) data = { shop_id: 'SHOP_001', status: shopStatus };
      else if (record.calls.some(c => c[0] === 'maybeSingle')) data = linked ? { uid: 'linked-user' } : null;
      return Promise.resolve({ data, error: brokenDb ? { code: 'test' } : null }).then(resolve, reject);
    };
    return chain;
  } });
  const fetcher = async () => new Response(JSON.stringify({ sub: 'verified-user', aud, exp }), { status: 200 });
  return { handler: makeHandler({ env, createDb, fetcher }), queries };
}
function request(payload, headers = {}) {
  return new Request('https://example.supabase.co/functions/v1/admin-api', {
    method: 'POST', headers: { 'content-type': 'application/json', authorization: 'Bearer token', ...headers },
    body: JSON.stringify({ action: 'access', shop_id: 'SHOP_001', ...payload })
  });
}
test('referral is claimed with verified LINE identity and the current shop', async () => {
  const claims = [];
  const env = name => ({ LINE_CHANNEL_ID_PLAYER: 'player', SUPABASE_URL: 'https://example.supabase.co',
    SUPABASE_SERVICE_ROLE_KEY: 'server-only' })[name];
  const handler = makeHandler({
    env,
    fetcher: async () => Response.json({ sub: 'verified-player', aud: 'player', exp: Date.now() / 1000 + 60 }),
    createDb: () => ({
      from(table) {
        const chain = { select: () => chain, eq: () => chain, maybeSingle: async () => ({
          data: table === 'shops' ? { status: 'active' } : null,
        }) };
        return chain;
      },
      rpc: async (name, args) => { claims.push({ name, args }); return { error: null }; },
    }),
  });
  const payload = { action: 'player_profile', referral_member_id: 'M0001', uid: 'spoofed-player' };
  assert.equal((await handler(request(payload))).status, 200);
  assert.equal((await handler(request({ ...payload, referral_member_id: undefined }))).status, 200);
  assert.deepEqual(claims, [{
    name: 'claim_daily_player_referral', args: { p_shop: 'SHOP_001', p_player: 'verified-player', p_member: 'M0001' },
  }]);
});

test('server uses verified LINE identity and returns active staff', async () => {
  const { handler, queries } = setup();
  const response = await handler(request({ uid: 'attacker', role: 'Superadmin' }));
  assert.equal(response.status, 200);
  assert.equal((await response.json()).staff.uid, 'verified-user');
  assert(queries[0].calls.some(c => c[0] === 'eq' && c[1] === 'uid' && c[2] === 'verified-user'));
});
test('membership-only, inactive, backer and unavailable shop cannot access legacy admin', async () => {
  for (const config of [{ absent: true }, { active: false }, { role: 'Backer' }, { shopStatus: 'inactive' }]) {
    const { handler } = setup(config);
    assert.equal((await handler(request())).status, 403);
  }
});
test('shop admin roles cannot open or close a shop without a platform grant', async () => {
  for (const role of ['Admin', 'Superadmin', 'Operator']) {
    const { handler, queries } = setup({ role });
    const response = await handler(request({
      action: 'platform_shop_control', target_shop_id: 'SHOP_002', setting: 'service_enabled', enabled: false,
    }));
    assert.equal(response.status, 403);
    assert.deepEqual(await response.json(), { ok: false, code: 'PLATFORM_ADMIN_REQUIRED' });
    assert(queries.every(query => query.table === 'platform_shop_admins'));
  }
});
test('expired and wrong-channel tokens are rejected before database access', async () => {
  for (const config of [{ exp: 1 }, { aud: 'wrong-channel' }]) {
    const { handler, queries } = setup(config);
    assert.equal((await handler(request())).status, 401);
    assert.equal(queries.length, 0);
  }
});
test('query always receives server shop predicate even when omitted by caller', async () => {
  const { handler, queries } = setup();
  const response = await handler(request({ ...base, action: 'query' }));
  assert.equal(response.status, 200);
  assert(queries[2].calls.some(c => c[0] === 'eq' && c[1] === 'shop_id' && c[2] === 'SHOP_001'));
});
test('legacy direct backer log inserts are rejected before mutation', async () => {
  const { handler, queries } = setup({ linked: false });
  const response = await handler(request({ action: 'query', table: 'backer_logs', operation: 'insert', values: { uid: 'foreign', round_id: 'r' } }));
  assert.equal(response.status, 403);
  assert(!queries.some(q => q.calls.some(c => c[0] === 'insert')));
});
test('untrusted origins and database failures fail closed', async () => {
  assert.equal((await setup().handler(request({}, { origin: 'https://untrusted.test' }))).status, 403);
  const result = await setup({ brokenDb: true }).handler(request());
  assert.equal(result.status, 500);
  assert.deepEqual(await result.json(), { ok: false, code: 'DATABASE_ERROR' });
});
test('player entry exposes only the requested active shop name and verified add-friend link', async () => {
  const shops = {
    SHOP_000: { shop_name: 'Demo', status: 'active', line_oa_bot_uid: null, token: 'demo-token' },
    SHOP_001: { shop_name: 'One', status: 'active', line_oa_bot_uid: 'bot-one', token: 'one-token' },
    SHOP_002: { shop_name: 'Two', status: 'active', line_oa_bot_uid: 'bot-two', token: 'wrong-token' },
    SHOP_003: { shop_name: 'Closed', status: 'Inactive', token: 'closed-token' },
    SHOP_004: { shop_name: 'Trial', status: 'active', token: null },
  };
  const lookedUp = [];
  const handler = makeHandler({
    env: name => ({ SUPABASE_URL: 'https://example.supabase.co', SUPABASE_SERVICE_ROLE_KEY: 'server-only', SHOP_PLAYER_LIFF_IDS: 'SHOP_001=12345-AbC' })[name],
    createDb: () => ({ rpc: async (name, { p_shop }) => {
      assert.equal(name, 'read_shop_plan_features');
      return { data: { tables: p_shop !== 'SHOP_004' } };
    }, from(table) {
      let shop;
      return {
        select() { return this; },
        eq(column, id) { assert.equal(column, 'shop_id'); shop = shops[id]; return this; },
        async maybeSingle() {
          return { data: table === 'shops' ? shop : { line_oa_token: shop?.token } };
        }
      };
    } }),
    fetcher: async (url, options) => {
      assert.equal(url, 'https://api.line.me/v2/bot/info');
      const token = options.headers.Authorization.replace('Bearer ', '');
      lookedUp.push(token);
      return Response.json({ userId: 'bot-one', basicId: token === 'demo-token' ? '@demo' : '@one',
        pictureUrl: token === 'one-token' ? 'https://profile.line-scdn.net/one' : 'http://example.com/invalid' });
    },
  });
  const entry = shop_id => handler(request({ action: 'player_entry', shop_id }, { authorization: '' }));
  assert.deepEqual(await (await entry('SHOP_000')).json(), {
    ok: true, share_enabled: true, shop_name: 'Demo', shop_picture_url: null, add_friend_url: 'https://line.me/R/ti/p/%40demo', player_liff_id: null,
  });
  assert.deepEqual(await (await entry('SHOP_001')).json(), {
    ok: true, share_enabled: true, shop_name: 'One', shop_picture_url: 'https://profile.line-scdn.net/one', add_friend_url: 'https://line.me/R/ti/p/%40one', player_liff_id: '12345-AbC',
  });
  assert.equal((await (await entry('SHOP_002')).json()).add_friend_url, null);
  assert.equal((await entry('SHOP_003')).status, 404);
  assert.equal((await (await entry('SHOP_004')).json()).add_friend_url, null);
  assert.equal((await entry('OTHER')).status, 400);
  assert.equal((await (await entry('SHOP_001')).json()).shop_picture_url, 'https://profile.line-scdn.net/one');
  assert.deepEqual(lookedUp, ['demo-token', 'one-token', 'wrong-token']);
});
test('client sends LINE token and query, surfaces rejected requests without success', async () => {
  const calls = [];
  const context = vm.createContext({ AbortSignal, liff: { getIDToken: () => 'line-token' }, fetch: async (url, opts) => {
    calls.push({ url, opts });
    return new Response(JSON.stringify({ ok: true, data: [{ table_no: '5' }] }));
  } });
  vm.runInContext(fs.readFileSync(new URL('../admin-api-client.js', import.meta.url), 'utf8'), context);
  const client = context.createAdminApiClient({ SUPABASE_URL: 'https://example.supabase.co', SUPABASE_ANON_KEY: 'public' }, () => 'SHOP_001');
  const result = await client.from('tables').select('*').eq('shop_id', 'SHOP_001').order('created_at', { ascending: true });
  assert.equal(result.data[0].table_no, '5');
  assert.equal(calls[0].opts.headers.Authorization, 'Bearer line-token');
  assert.equal(JSON.parse(calls[0].opts.body).operation, 'select');
  context.fetch = async () => new Response(JSON.stringify({ ok: false, code: 'ADMIN_REQUIRED' }), { status: 403 });
  await assert.rejects(async () => await client.from('tables').delete().eq('table_no', '5'), /ADMIN_REQUIRED/);
});
test('transient failures retry reads but never replay a write', async () => {
  let calls = 0;
  const context = vm.createContext({
    AbortSignal, setTimeout: callback => callback(),
    liff: { getIDToken: () => 'line-token' },
    fetch: async () => ++calls === 1 ? new Response('<html>Temporary error</html>')
      : new Response(JSON.stringify({ ok: true, data: ['recovered'] })),
  });
  vm.runInContext(fs.readFileSync(new URL('../admin-api-client.js', import.meta.url), 'utf8'), context);
  const client = context.createAdminApiClient({ SUPABASE_URL: 'https://example.supabase.co' }, () => 'SHOP_005');
  assert.deepEqual((await client.from('rounds').select()).data, ['recovered']);
  assert.equal(calls, 2);
  context.fetch = async () => {
    if (++calls === 3) throw new DOMException('Timed out', 'TimeoutError');
    return new Response(JSON.stringify({ ok: true, staff: { role: 'Cashier' } }));
  };
  assert.equal((await client.access()).staff.role, 'Cashier');
  assert.equal(calls, 4);
  context.fetch = async () => { calls++; throw new DOMException('Timed out', 'TimeoutError'); };
  await assert.rejects(client.approveWalletDeposit(30), /ADMIN_API_TIMEOUT/);
  assert.equal(calls, 5);
});

test('patched HTML retains original controls and uses the new access check', () => {
  const originalIds = JSON.parse(fs.readFileSync(new URL('./original-admin-ids.json', import.meta.url), 'utf8')); 
  const patched = fs.readFileSync(new URL('../admin.html', import.meta.url), 'utf8');
  const ids = text => [...text.matchAll(/\bid="([^"]+)"/g)].map(m => m[1]);
  for (const id of originalIds) assert(ids(patched).includes(id), id);
  assert(patched.includes('await _supabase.access()'));
  assert(!patched.includes('supabase.createClient('));
  for (const match of patched.matchAll(/<script>([\s\S]*?)<\/script>/g)) new vm.Script(match[1]);
});

test('cash deposits and withdrawals enter the selected shop queue', async () => {
  const uid = 'U' + 'a'.repeat(32);
  const insertions = [];
  const env = name => ({
    LINE_CHANNEL_ID_PLAYER: 'channel', SUPABASE_URL: 'https://example.supabase.co',
    SUPABASE_SERVICE_ROLE_KEY: 'server-only',
  })[name];
  const rows = {
    shops: { status: 'active' },
    users: { uid, status: 'Active', role: 'Customer', member_id: 'M0001' },
    membership_applications: { state: 'Approved', member_id: 'M0001' },
    system_settings: { withdrawal_fee_mode: 'none' },
    shop_oa_runtime: null,
  };
  const createDb = () => ({
    from(table) {
      const query = {
        select: () => query, eq: () => query, order: () => query, limit: () => query,
        maybeSingle: async () => ({ data: rows[table] }),
        insert: row => { insertions.push(row); return query; },
        single: async () => ({ data: { id: 42 } }),
      };
      return query;
    },
  });
  const fetcher = async () => Response.json({ sub: uid, aud: 'channel', exp: Date.now() / 1000 + 60 });
  const handler = makeHandler({ env, createDb, fetcher });

  for (const shop_id of ['SHOP_000', 'SHOP_001', 'SHOP_002']) {
    for (const [type, method, fee_option] of [
      ['ฝากเงิน', 'เงินสด', '-'],
      ['ถอนเงิน', 'โอนเงิน', 'ไม่หักค่าน้ำ'],
    ]) {
      const response = await handler(request({ action: 'wallet_request', shop_id, type, method, amount: '100.50' }));
      assert.equal(response.status, 200);
      assert.deepEqual(await response.json(), { ok: true, status: 'Pending' });
      assert.deepEqual(insertions.pop(), {
        shop_id, uid, member_id: 'M0001', display_name: 'M0001', type, method,
        amount: 100.5, fee_option, slip_url: '', status: 'Pending',
      });
    }
  }
  const payload = { action: 'wallet_request', type: 'ฝากเงิน', method: 'โอนเงิน', amount: '100.50' };
  const prefix = 'https://example.supabase.co/storage/v1/object/public/slips/slips/';
  const wrongShop = await handler(request({ ...payload, slip_url: prefix + 'SHOP_002_' + uid + '_1794469694900.png' }));
  assert.equal((await wrongShop.json()).code, 'WALLET_SLIP_INVALID');
  const slip_url = prefix + 'SHOP_001_' + uid + '_1794469694900.png';
  const valid = await handler(request({ ...payload, slip_url }));
  assert.equal(valid.status, 200);
  assert.equal(insertions.pop().slip_url, slip_url);
});

test('a shop invitation is issued only with the active shop owned by the verified LINE account', async () => {
  const expires = new Date(Date.now() + 86400000).toISOString();
  const writes = [];
  const handler = makeHandler({
    env: name => ({
      SUPABASE_URL: 'https://example.supabase.co', SUPABASE_SERVICE_ROLE_KEY: 'server-only',
      LINE_CHANNEL_ID_ADMIN: 'channel',
    })[name],
    fetcher: async () => Response.json({ sub: 'verified-user', aud: 'channel', exp: Date.now() / 1000 + 60 }),
    createDb: () => ({ from(table) {
      const filters = {};
      return {
        select() { return this; },
        eq(key, value) { filters[key] = value; return this; },
        in() { return this; },
        async maybeSingle() {
          if (table === 'shops') return { data: { status: filters.shop_id === 'SHOP_003' ? 'Inactive' : 'active' } };
          assert.equal(table, 'users');
          assert.equal(filters.member_id, 'M0000');
          assert.equal(filters.uid, 'verified-user');
          assert.equal(filters.status, 'Active');
          return { data: ['SHOP_001', 'SHOP_003'].includes(filters.shop_id) ? { uid: filters.uid } : null };
        },
        insert(row) { writes.push(row); return this; },
        async single() { return { data: { invite_id: 'invitation', expires_at: expires } }; },
      };
    } }),
  });
  const invite = referrer_shop_id => handler(request({
    action: 'platform_issue_shop_invite', referrer_shop_id, created_by: 'untrusted-user',
  }));
  assert.equal((await invite('')).status, 400);
  assert.equal((await invite('SHOP_002')).status, 403);
  assert.equal((await invite('SHOP_003')).status, 403);
  assert.deepEqual(writes, []);
  assert.equal((await invite('SHOP_001')).status, 200);
  assert.deepEqual(writes, [{
    created_by: 'verified-user', referrer_shop_id: 'SHOP_001', referral_tier: 'standard',
  }]);
});

test('MC can read shop round status and finalize via the existing settlement RPC', async () => {
  const calls = [];
  const { handler, queries } = setup({ role: 'MC', rpc: async (name, args) => {
    calls.push([name, args]);
    if (name === 'open_staff_round') return { data: { code: 'OPENED', round_id: 'R-1' } };
    if (name === 'close_round_with_coverage') return { data: { code: 'RESERVED', shortfall: 0 } };
    return { data: name === 'place_guest_cash_table_bet' ? { code: 'PLACED', bet_id: args.p_id } : 'ENDED' };
  } });
  const send = async payload => {
    queries.length = 0;
    return handler(request({ shop_id: 'SHOP_005', ...payload }));
  };
  assert.equal((await send({ action: 'access' })).status, 200);
  assert.equal((await send({ action: 'query', table: 'rounds' })).status, 200);
  assert.ok(queries.at(-1).calls.some(call => call.join(':') === 'eq:shop_id:SHOP_005'));
  const round = { round_id: 'R-1', weight: 22 };
  for (const payload of [
    { action: 'round_finalize_balanced', ...round },
    { action: 'query', table: 'tables', operation: 'update', values: { cash_limit: 10000 } },
    { action: 'query', table: 'users' },
    { action: 'query', table: 'rounds', operation: 'update', values: { status: 'Closed' } }
  ]) {
    assert.equal((await send(payload)).status, 403);
  }
  assert.equal((await send({ action: 'table_correct_bet' })).status, 400);
  assert.equal((await send({ action: 'round_finalize', ...round, weight: 0 })).status, 400);
  assert.equal((await send({ action: 'round_finalize', ...round })).status, 200);
  assert.deepEqual(calls, [['finalize_staff_round', { p_shop: 'SHOP_005', p_round: 'R-1', p_weight: 22 }]]);
  assert.equal((await send({ action: 'query', table: 'bets' })).status, 200);
  assert.ok(queries.at(-1).calls.some(call => call.join(':') === 'eq:cash_table:true'));
  assert.equal((await send({ action: 'query', table: 'tables' })).status, 200);
  const betId = '36baba56-4c79-454c-bfb0-dfb9a5254534';
  assert.equal((await send({ action: 'table_cash_bet', table_no: '1', round_id: 'R-1',
    bet_id: betId, bet_type: 'คู่', amount: '10000' })).status, 200);
  assert.equal(calls.at(-1)[0], 'place_guest_cash_table_bet');
  assert.equal(calls.at(-1)[1].p_amount, '10000');
  assert.equal((await send({ action: 'round_open' })).status, 200);
  assert.deepEqual(calls.at(-1), ['open_staff_round', { p_shop: 'SHOP_005' }]);
  assert.equal((await send({ action: 'round_close_with_coverage', round_id: 'R-1' })).status, 200);
  assert.deepEqual(calls.at(-1), ['close_round_with_coverage', { p_shop: 'SHOP_005', p_round: 'R-1' }]);
  const inactive = setup({ role: 'MC', active: false });
  assert.equal((await inactive.handler(request({ action: 'round_finalize', ...round }))).status, 403);
});

test('MC authorization is resolved per shop even when the same LINE account is a customer elsewhere', async () => {
  const calls = [];
  const roles = { SHOP_001: 'MC', SHOP_002: 'Customer', SHOP_005: 'MC' };
  const handler = makeHandler({
    env: name => ({ LINE_CHANNEL_ID_ADMIN: 'channel', SUPABASE_URL: 'https://example.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY: 'server-only' })[name],
    fetcher: async () => Response.json({ sub: 'operator', aud: 'channel', exp: Date.now() / 1000 + 60 }),
    createDb: () => ({
      from(table) {
        const filters = {};
        const chain = {
          select: () => chain,
          eq(key, value) { filters[key] = value; return chain; },
          async maybeSingle() {
            if (table === 'shops') return { data: { status: 'active' } };
            assert.equal(table, 'users');
            assert.equal(filters.uid, 'operator');
            return { data: { role: roles[filters.shop_id], status: 'Active' } };
          }
        };
        return chain;
      },
      async rpc(name, args) {
        if (name === 'resolve_shop_staff_line') return { data: args.p_admin_uid };
        calls.push([name, args]);
        return { data: 'ENDED' };
      }
    })
  });
  for (const shop_id of Object.keys(roles)) {
    const response = await handler(request({ shop_id, action: 'round_finalize', round_id: 'R-1', weight: 22 }));
    assert.equal(response.status, shop_id === 'SHOP_002' ? 403 : 200);
  }
  assert.deepEqual(calls, ['SHOP_001', 'SHOP_005'].map(p_shop =>
    ['finalize_staff_round', { p_shop, p_round: 'R-1', p_weight: 22 }]
  ));
});

test('Cashier can close a round and uses only dedicated APIs for coverage and results', () => {
  const target = { table:'rounds', operation:'update', filters:[{op:'eq', column:'round_id', value:'R-1'}] };
  const close = { ...target, values: { status: 'Closed' } };
  assert.equal(validateQuery(close, 'Cashier', 'SHOP_001').operation, 'update');
  assert.throws(() => validateQuery(close, 'Operator', 'SHOP_001'), /ADMIN_REQUIRED/);
  for (const values of [{resolver_type:'shop'},{resolver_type:'backer'},{status:'Open'},{status:'Ended'},{weight:22},{result:'คู่'},{status:'Closed',weight:22}]) {
    assert.throws(() => validateQuery({ ...target, values }, 'Cashier', 'SHOP_001'), /ADMIN_REQUIRED/);
  }
  assert.throws(() => validateQuery({ ...target, operation:'insert', values:{round_id:'R-2'} },
    'Cashier', 'SHOP_001'), /ADMIN_REQUIRED/);
});

test('only authorized shop staff can open or finalize a round through the round RPCs', async () => {
  const open = { action:'round_open', round_id:'untrusted', duration:5000 };
  const finalize = { action:'round_finalize', round_id:'R-1', weight:22, payout:5000 };
  for (const config of [{role:'Operator'}, {role:'Customer'}, {role:'Cashier',active:false}]) {
    const {handler} = setup(config);
    for (const payload of [open,finalize]) assert.equal((await handler(request(payload))).status,403);
  }
  const calls = [];
  const {handler, queries} = setup({ role:'Cashier', rpc:async (name, args) => {
    calls.push([name,args]);
    return {data:name === 'open_staff_round' ? {code:'OPENED',round_id:'R-2'} : 'ENDED'};
  } });
  assert.equal((await (await handler(request(open))).json()).round_id,'R-2');
  queries.length = 0;
  assert.equal((await handler(request(finalize))).status,200);
  assert.deepEqual(calls, [
    ['open_staff_round',{p_shop:'SHOP_001'}],
    ['finalize_staff_round',{p_shop:'SHOP_001',p_round:'R-1',p_weight:22}],
  ]);
});

test('automatic coverage uses the verified shop and exposes shortfall to the cashier', async () => {
  const close = { action:'round_close_with_coverage', round_id:'R-1', allocations:{ forged:'999' } };
  for (const role of ['Operator', 'Customer', 'Backer']) {
    const {handler} = setup({ role, rpc: () => assert.fail('must not reach RPC') });
    assert.equal((await handler(request(close))).status,403);
  }
  const outcome = { code:'BACKER_BALANCE_INSUFFICIENT', closed_now:true, shortfall:200 };
  const {handler} = setup({ role:'Cashier', rpc:async (name, args) => {
    assert.equal(name,'close_round_with_coverage');
    assert.deepEqual(args,{p_shop:'SHOP_001',p_round:'R-1'});
    return {data:outcome};
  } });
  assert.deepEqual(await (await handler(request(close))).json(),{ok:true,...outcome});
  const admin = setup({ role:'Admin', rpc:async (name, args) => {
    assert.equal(name,'set_coverage_fund');
    assert.equal(args.p_rate,null);
    assert.equal(args.p_funded,300);
    return {data:'SAVED'};
  } });
  assert.equal((await admin.handler(request({action:'coverage_fund',recipient:'team',funded:300}))).status,200);
});

test('daily report labels cash movements separately from wallet credit and performance', () => {
  return import('data:text/javascript;base64,' + Buffer.from(source).toString('base64')).then(({ dailyFinanceFlex }) => {
    const message = dailyFinanceFlex('2026-11-13', 'บ่อทดสอบ', {
      coverage:{ handover:{ cash_in:210, cash_out:0, transfer_in:80 }, total_net_fee:95,
        channels:{ wallet:{ net_fee:70, referral:15 }, table:{ net_fee:25, referral:0 } } },
      wallet_summary:{ credited:900, paid:300, available:652.5, held:0, held_day:0, bonus:0 },
    });
    assert.equal(message.type, 'flex');
    assert.match(message.altText, /บ่อทดสอบ/);
    const rows = new Map(message.contents.body.contents.flatMap(item => item.contents ?? []).filter(item => item.layout === 'horizontal')
      .map(item => item.contents.map(cell => cell.text)));
    assert.equal(rows.get('รวมค่าน้ำสุทธิ'), '฿95');
    assert.equal(rows.get('ค่าแนะนำเข้าโบนัส'), '฿15');
    assert.equal(rows.get('โอนชำระโต๊ะเข้าร้าน'), '฿80');
    assert.equal(rows.get('เครดิต Wallet เพิ่มวันนี้'), '฿900');
    assert.equal(rows.get('Wallet ใช้ได้รวมล่าสุด'), '฿652.5');
    assert.equal(rows.has('ถอนรอจ่ายวันนี้'), false);
    assert.equal(rows.has('จ่ายสดให้ลูกค้า'), false);
  });
});

test('daily report sends only to the configured partner group', async () => {
  const owner = 'U' + 'a'.repeat(32);
  const group = 'C' + 'b'.repeat(32);
  const partner = 'C' + 'c'.repeat(32);
  const shop = { status:'active' };
  const staff = { role:'Admin', status:'Active', member_id:'M0000' };
  const settings = { shop_name:'บ่อทดสอบ', line_oa_token:'shop-token', membership_notice_recipient_uid:owner, admin_group_id:group };
  const sent = [];
  const env = name => ({ LINE_CHANNEL_ID_ADMIN:'admin', SUPABASE_URL:'https://example.supabase.co', SUPABASE_SERVICE_ROLE_KEY:'secret' })[name];
  const db = {
    from(table) {
      const row = { users:staff, shops:shop, shop_oa_runtime:settings }[table];
      const query = { select:()=>query, eq:()=>query, maybeSingle:async()=>({ data:row }) };
      return query;
    },
    async rpc(name,args) {
      if (name === 'read_shop_wallet_audit') {
        assert.equal(args.p_shop, 'SHOP_001');
        return { data: { as_of: '2026-11-13T13:00:00Z', total: 5000, count: 1,
          accounts: [{ member_id: 'M0001', balance: 5000, role: 'Promoter', status: 'Active',
            movements: [], slips: [] }] } };
      }
      if (name === 'save_daily_cashier_reserve') {
        assert.equal(staff.role, 'Admin');
        assert.equal(args.p_actor, owner);
        assert.equal(args.p_opening, 10000);
        return { data:{ code:'SAVED', cashFloat:10000, cashAdded:8000, revision:2 } };
      }
      if (name === 'read_daily_cashier_reserve') return { data:{ cashFloat:10000, cashAdded:8000, revision:2 } };
      assert(['daily_group_finance_report','daily_round_coverage_report','daily_cashier_wallet_summary'].includes(name));
      if (name === 'daily_cashier_wallet_summary') return { data:{ available:400, held:600, held_day:600, credited:1000, paid:0, bonus:20 } };
      if (name === 'daily_round_coverage_report') return { data:{ settled_bills:0, total_net_fee:3062,
        handover:{ cash_in:15500, cash_out:18540, staff_advance:0, transfer_in:5000 },
        rounds:Array.from({ length:13 }, (_, i) => ({
          round_id:'R-' + i, wallet_stake:100, wallet_fee:5, table_stake:200, table_fee:10,
        })) } };
      assert.deepEqual(args,{ p_shop:'SHOP_001', p_day:'2026-11-13' });
      return { data:{ customer_wallet_liability:500, wallet_as_of:'2026-11-13T13:00:00Z' } };
    },
  };
  const handler = makeHandler({ env, createDb:()=>db, fetcher:async (url,options) => {
    if (url.includes('/verify')) return Response.json({ sub:owner, aud:'admin', exp:Date.now()/1000+60 });
    sent.push(JSON.parse(options.body));
    return new Response();
  } });
  const send = () => handler(request({ action:'table_send_cash_report',day:'2026-11-13',
    delivery_id:'97b30417-a83c-4825-97da-16132977b4b3',
    handover:{ cashFloat:999999, cashAdded:999999, countedCash:999999, reserveRevision:2 } }));
  assert.equal((await send()).status,409);
  shop.partner_group_id = partner;
  const save = () => handler(request({ action:'coverage_report', day:'2026-11-13',
    save_cash_reserve:true, cash_float:10000, cash_added:8000, revision:1 }));
  assert.equal((await save()).status, 200);
  staff.role = 'Cashier';
  staff.member_id = 'M0001';
  assert.equal((await save()).status, 403);
  assert.equal((await (await send()).json()).recipient_type,'partner_group');
  assert.doesNotMatch(JSON.stringify(sent[0]), /999,999/);
  staff.role = 'Admin';
  staff.member_id = 'M0000';
  assert.equal((await handler(request({ action:'wallet_balance_audit', member_id:'M0001' }))).status,200);
  assert.equal((await handler(request({ action:'table_send_cash_report',day:'2026-11-13',
    member_id:'M0001',delivery_id:'97b30417-a83c-4825-97da-16132977b4b3' }))).status,200);
  assert.deepEqual(sent[0].messages.map(message => message.type), ['flex']);
  assert.doesNotMatch(JSON.stringify(sent[0]), /SHOP001-M0001|R-12|ถอนจ่ายวันนี้|฿0/);
  for (const amount of ['14,960', '3,062', '11,898']) assert.match(JSON.stringify(sent[0]), new RegExp(amount));
  assert.match(JSON.stringify(sent[0]), /Wallet ใช้ได้รวมล่าสุด/);
  assert.match(JSON.stringify(sent[1]), /รายละเอียด Wallet SHOP001-M0001/);
  shop.partner_group_id = 'invalid';
  assert.equal((await send()).status,409);
  assert.deepEqual(sent.map(message => message.to),[partner,partner]);
});

test('only verified cashier or admin can correct cash-table bills in their own shop', async () => {
  const calls = [];
  const payload = {
    action: 'table_correct_bet', operation: 'edit', table_no: '1', round_id: 'round-one',
    request_id: '11111111-1111-1111-1111-111111111111', bet_id: '22222222-2222-2222-2222-222222222222',
    reason: '  ตรวจยอด  ', side: 'คู่', amount: '200', expected_side: 'คี่', expected_amount: '100',
    uid: 'forged', role: 'Admin',
  };
  function handler(role, active = true) {
    const values = { LINE_CHANNEL_ID_ADMIN: 'channel', LINE_CHANNEL_ID_PLAYER: 'channel',
      SUPABASE_URL: 'https://example.supabase.co', SUPABASE_SERVICE_ROLE_KEY: 'server-only' };
    return makeHandler({
      env: name => values[name],
      fetcher: async () => Response.json({ sub: 'verified-user', aud: 'channel', exp: Date.now() / 1000 + 60 }),
      createDb: () => ({
        from(table) {
          const filters = {};
          const chain = { select: () => chain, eq(key, value) { filters[key] = value; return chain; },
            maybeSingle: async () => ({ data: table === 'shops' ? { status: 'active' }
              : filters.shop_id === 'SHOP_001' && filters.uid === 'verified-user'
                ? { role, status: active ? 'Active' : 'Inactive' } : null }) };
          return chain;
        },
        async rpc(name, args) {
        if (name === 'resolve_shop_staff_line') return { data: args.p_admin_uid }; calls.push([name,args]); return { data: 'RECORDED' }; },
      }),
    });
  }
  for (const role of ['Operator','Customer','Promoter']) {
    assert.equal((await handler(role)(request(payload))).status, 403);
  }
  assert.equal((await handler('Cashier', false)(request(payload))).status, 403);
  assert.equal((await handler('Cashier')(request({ ...payload, shop_id: 'SHOP_002' }))).status, 403);
  assert.equal((await handler('Cashier')(request({ ...payload, reason: '  ' }))).status, 400);
  assert.equal((await handler('Cashier')(request({ action: 'player_state' }))).status, 403);
  assert.equal((await handler('Cashier')(request({ action: 'wallet_approve_withdrawal' }))).status, 403);
  for (const [amount, code] of [['0','BET_MINIMUM'], ['99','BET_MINIMUM'], ['100.50','BET_WHOLE_HUNDREDS'], ['150','BET_WHOLE_HUNDREDS']]) {
    const rejected = await handler('Cashier')(request({ ...payload, amount }));
    assert.equal((await rejected.json()).code, code);
  }
  assert.equal(calls.length, 0);
  for (const role of ['Cashier','Admin','Superadmin']) {
    assert.equal((await handler(role)(request(payload))).status, 200);
  }
  assert.equal(calls.length, 3);
  assert.deepEqual(calls[0], ['correct_cash_table_bet', {
    p_shop: 'SHOP_001', p_actor: 'verified-user', p_round: 'round-one', p_table: '1',
    p_request: payload.request_id, p_bet: payload.bet_id, p_operation: 'edit', p_reason: 'ตรวจยอด',
    p_side: 'คู่', p_amount: '200', p_expected_side: 'คี่', p_expected_amount: '100',
  }]);
});

test('cashier can open or close their own table, and cannot use generic financial writes', () => {
  const shop = 'SHOP_001';
  const request = { table: 'tables', operation: 'update', values: { is_open: false },
    filters: [{ op: 'eq', column: 'table_no', value: '1' }] };
  assert.equal(validateQuery(request, 'Cashier', shop).operation, 'update');
  for (const values of [{ cash_limit: 999 }, { is_open: true, credit: 999 }, { table_name: 'rename' }]) {
    assert.throws(() => validateQuery({ ...request, values }, 'Cashier', shop), /ADMIN_REQUIRED/);
  }
  for (const table of ['users','system_settings','transactions','topup_requests']) {
    assert.throws(() => validateQuery({ table }, 'Cashier', shop), /ADMIN_REQUIRED/);
  }
  assert.throws(() => validateQuery({ ...request, table: 'bets', values: { status: 'Cancelled' } }, 'Cashier', shop),
    /ADMIN_REQUIRED/);
});

test('active Cashier and Operator signed into Player are routed to the back office of the selected shop', async () => {
  const reads = [];
  let active = true;
  let role = 'Cashier';
  const handler = makeHandler({
    env: name => ({ LINE_CHANNEL_ID_PLAYER:'player', SUPABASE_URL:'https://example.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY:'server-only' })[name],
    fetcher: async () => Response.json({ sub:'verified-cashier', aud:'player', exp:Date.now() / 1000 + 60 }),
    createDb: () => ({
      from(table) {
        const filters = {};
        const chain = { select: () => chain, eq(key, value) { filters[key] = value; return chain; },
          maybeSingle: async () => {
            reads.push({ table, filters });
            return { data: table === 'shops' ? { status:'active' }
              : { role, status:active ? 'Active' : 'Inactive' } };
          } };
        return chain;
      },
    }),
  });
  const shop_id = 'SHOP_005';
  const profile = { shop_id, action:'player_profile', referral_member_id:'M0001', uid:'forged' };
  assert.deepEqual(await (await handler(request(profile))).json(), {
    ok:true, destination:'admin_tables', shop_id,
  });
  assert.deepEqual(reads, [
    { table:'shops', filters:{ shop_id } },
    { table:'users', filters:{ uid:'verified-cashier', shop_id } },
  ]);
  for (const payload of [{ ...profile, include_wallet_requests:true }, { shop_id, action:'player_place_bet' },
    { shop_id, action:'wallet_request' }]) {
    assert.equal((await handler(request(payload))).status, 403);
  }
  assert.equal((await (await handler(request({ shop_id, action:'player_state' }))).json()).code, 'CASHIER_ADMIN_REQUIRED');
  role = 'Operator';
  assert.deepEqual(await (await handler(request(profile))).json(), { ok:true, destination:'admin_tables', shop_id });
  assert.equal((await (await handler(request({ shop_id, action:'player_state' }))).json()).code, 'OPERATOR_ADMIN_REQUIRED');
  for (const action of ['player_place_bet','player_cancel_bet','player_bet_history','wallet_request']) {
    assert.equal((await handler(request({ shop_id, action }))).status, 403);
  }
  role = 'MC';
  assert.deepEqual(await (await handler(request(profile))).json(), { ok:true, destination:'admin_dashboard', shop_id });
  assert.equal((await (await handler(request({ shop_id, action:'player_state' }))).json()).code, 'MC_ADMIN_REQUIRED');
  assert.equal((await handler(request({ shop_id, action:'player_place_bet' }))).status, 403);
  active = false;
  assert.equal((await handler(request(profile))).status, 403);
});

test('Operator can open their own tables and cannot rename, create or adjust balances', async () => {
  const target = { table:'tables', operation:'update', filters:[{ op:'eq', column:'table_no', value:'1' }] };
  assert.equal(validateQuery({ ...target, values: { is_open:true } }, 'Operator', 'SHOP_001').operation, 'update');
  assert.equal(validateQuery({ ...target, values: { table_name:'ริมบ่อ' } }, 'Admin', 'SHOP_001').operation, 'update');
  for (const values of [{ table_name:'ริมบ่อ' },{ credit:100 },{ cash_limit:100 },{ is_hidden:true }]) {
    assert.throws(() => validateQuery({ ...target, values }, 'Operator', 'SHOP_001'), /ADMIN_REQUIRED/);
  }
  assert.throws(() => validateQuery({ table:'tables', operation:'insert', values:{ table_no:'2' } },
    'Operator', 'SHOP_001'), /ADMIN_REQUIRED/);
  const { handler } = setup({ role:'Operator' });
  assert.equal((await handler(request({ action:'table_bulk_create', count:2, cash_limit:'300' }))).status, 403);
});

test('Cashier can read banker payouts and only Admin can record a withdrawal', async () => {
  const action = 'banker_payout';
  const day = '2026-11-17';
  const id = '01234567-0123-4123-8123-0123456789ab';
  const payout = { action, operation: 'pay', request_id: id, amount: 999, recipient: 'forged' };
  const cashier = setup({ role: 'Cashier', rpc: async (name, args) => {
    assert.equal(name, 'daily_banker_payout_report');
    assert.deepEqual(args, { p_shop: 'SHOP_001', p_day: day });
    return { data: [{ pending: 200 }] };
  } });
  assert.deepEqual(await (await cashier.handler(request({ action, operation: 'report', day }))).json(),
    { ok: true, bankers: [{ pending: 200 }] });
  cashier.queries.length = 0;
  assert.equal((await cashier.handler(request(payout))).status, 403);
  const operator = setup({ role: 'Operator', rpc: () => assert.fail('Operator must not read payout reports') });
  assert.equal((await operator.handler(request({ action, operation: 'report', day }))).status, 403);

  const admin = setup({ rpc: async (name, args) => {
    assert.equal(name, 'record_banker_payout');
    assert.deepEqual(args, {
      p_shop: 'SHOP_001', p_actor: 'verified-user', p_action: 'pay', p_request: id, p_recipient: null, p_amount: null,
    });
    return { data: 'RECORDED' };
  } });
  assert.equal((await admin.handler(request(payout))).status, 200);
});

test('rich menus accept blank food and booking links and preserve two-panel drafts', () => {
  const parse = new Function('fail', source.slice(source.indexOf('function parseShopRichMenu('),
    source.indexOf('function richMenuLine(')) + '\nreturn parseShopRichMenu;')(code => { throw Error(code); });
  const data = fs.readFileSync(new URL('../assets/rich-menu-standard-2500x843.jpg', import.meta.url)).toString('base64');
  const areas = [0, 833, 1667].map((x, i) => ({ x, y: 0, width: [833, 834, 833][i], height: 843 }));
  const draft = { data, mime: 'image/jpeg', height: 843, food_url: '', booking_url: '', areas };
  assert.deepEqual(parse(draft).draft.areas, areas);
  assert.equal(parse(draft).draft.booking_url, '');
  assert.throws(() => parse({ ...draft, booking_url: 'javascript:alert(1)' }), /RICH_MENU_INVALID/);
  assert.throws(() => parse({ ...draft, areas: [areas[0], { ...areas[1], x: 800 }, areas[2]] }), /RICH_MENU_INVALID/);
  assert.equal(parse({ ...draft, booking_url: undefined, areas: [0, 1250].map(x =>
    ({ x, y: 0, width: 1250, height: 843 })) }).draft.areas.length, 2);
});

test('promoter team routes use the verified actor and the matching LINE channel', async () => {
  const calls = [];
  const channels = [];
  const handler = makeHandler({
    env: name => ({ LINE_CHANNEL_ID_PLAYER: 'player', LINE_CHANNEL_ID_ADMIN: 'admin',
      SUPABASE_URL: 'https://example.supabase.co', SUPABASE_SERVICE_ROLE_KEY: 'server-only' })[name],
    fetcher: async (_url, { body }) => {
      const aud = body.get('client_id');
      channels.push(aud);
      return Response.json({ sub: 'verified-account', aud, exp: Date.now() / 1000 + 60 });
    },
    createDb: () => ({ async rpc(name, args) {
        if (name === 'resolve_shop_staff_line') return { data: args.p_admin_uid };
      if (name === 'read_shop_plan_features') return { data: { promoters: true } };
      calls.push({ name, ...args });
      return { data: { code: 'OK' } };
    } })
  });
  const action = 'promoter_team';
  assert.equal((await handler(request({ action, operation: 'read', shop_id: 'SHOP_002', actor: 'forged',
    promoter_portal: true }))).status, 200);
  const requestId = '00000000-0000-0000-0000-000000000042';
  assert.equal((await handler(request({ action, operation: 'consent', request_id: requestId, promoter_portal: true }))).status, 200);
  assert.equal((await handler(request({ action, operation: 'approve', request_id: requestId }))).status, 200);
  assert.equal((await handler(request({ action, operation: 'assign', base_rate: .01, tiers: [{}, {}, {}, {}] }))).status, 400);
  assert.deepEqual(channels, ['player', 'player', 'admin', 'admin']);
  assert.deepEqual(calls.map(({ name, p_shop, p_actor, p_admin, p_action }) =>
    [name, p_shop, p_actor, p_admin, p_action]), [
    ['manage_promoter_team', 'SHOP_002', 'verified-account', false, 'read'],
    ['manage_promoter_team', 'SHOP_001', 'verified-account', false, 'consent'],
    ['manage_promoter_team', 'SHOP_001', 'verified-account', true, 'approve']
  ]);
});

test('Promoters can use their verified LINE account at a signed cash table but cannot bet online', async () => {
  const account = { uid: 'verified-account', role: 'Promoter', status: 'Active', member_id: 'M0018' };
  let tableBets = 0;
  const handler = makeHandler({
    env: name => ({ LINE_CHANNEL_ID_PLAYER: 'player', SUPABASE_URL: 'https://example.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY: 'server-only' })[name],
    fetcher: async () => Response.json({ sub: account.uid, aud: 'player', exp: Date.now() / 1000 + 60 }),
    createDb: () => ({
      from(table) {
        const data = {
          shops: { status: 'active' },
          users: account,
          tables: { qr_generation: null, parent_table_no: null },
          membership_applications: { state: 'Approved', member_id: account.member_id }
        }[table];
        assert.ok(data);
        const chain = { select: () => chain, eq: () => chain, maybeSingle: async () => ({ data }) };
        return chain;
      },
      rpc(name, args) {
        assert.equal(name, 'place_guest_cash_table_bet');
        assert.equal(args.p_uid, account.uid);
        assert.equal(args.p_staff, false);
        tableBets++;
        return { data: { code:'PLACED', bet_id:args.p_id } };
      }
    })
  });
  const payload = {
    action: 'player_place_bet', round_id: 'R-1', amount: '100',
    bet_type: 'คู่', bet_id: '00000000-0000-0000-0000-000000000042',
  };
  const online = await handler(request(payload));
  assert.equal(online.status,403);
  assert.equal((await online.json()).code,'PLAYER_ACCESS_REQUIRED');
  const day = new Date(Date.now() + 3600000).toISOString().slice(0,10);
  const table = { ...payload, table_no:'3', table_day:day };
  assert.equal((await handler(request({ ...table, table_token:'invalid' }))).status,403);
  assert.equal(tableBets,0);
  const token = createHmac('sha256','server-only').update(JSON.stringify(['cash-table','SHOP_001','3',day])).digest('hex');
  assert.equal((await handler(request({ ...table, table_token:token, uid:'another-user' }))).status,200);
  assert.equal(tableBets,1);
});

test('new Promoter invitations verify the configured shop channel before accepting an unmapped LINE account', async () => {
  const calls = [];
  let existing = false;
  const uid = 'U' + '1'.repeat(32);
  const inviteId = '00000000-0000-0000-0000-000000000042';
  const handler = makeHandler({
    env: name => ({ LINE_CHANNEL_ID_PLAYER: 'central', SUPABASE_URL: 'https://example.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY: 'server-only' })[name],
    fetcher: async (url, options) => {
      if (options?.body?.get('id_token')) {
        assert.equal(options.body.get('client_id'), '12345');
        return Response.json({ sub: uid, aud: '12345', exp: Date.now() / 1000 + 60 });
      }
      if (String(url).includes('/oauth2/v2.1/verify')) return Response.json({ client_id: '12345' });
      if (String(url).endsWith('/v2/profile')) return Response.json({ userId: uid });
      if (String(url).includes('/friendship/')) return Response.json({ friendFlag: true });
      assert.fail('Unexpected LINE request');
    },
    createDb: () => ({
      from(table) {
        assert.equal(table, 'shops');
        const chain = { select: () => chain, eq: () => chain,
          maybeSingle: async () => ({ data: { player_liff_override: '12345-Abcd' } }) };
        return chain;
      },
      async rpc(name, args) {
        if (name === 'read_shop_plan_features') return { data: { promoters: true } };
        assert.equal(name, 'manage_promoter_signup_invite');
        calls.push(args);
        return { data: { code: 'OK', requires_approval: existing } };
      }
    })
  });
  const send = payload => handler(request({
    action: 'promoter_team_invite', operation: 'accept', invite_id: inviteId,
    uid: 'forged', ...payload
  }));
  assert.equal((await (await send({})).json()).code, 'SHOP_LIFF_REQUIRED');
  assert.equal((await (await send({ shop_login: true })).json()).code, 'LINE_FRIEND_REQUIRED');
  assert.equal((await send({ shop_login: true, operation: 'preview' })).status, 200);
  assert.equal((await send({ shop_login: true, line_access_token: 'friendship-proof' })).status, 200);
  existing = true;
  assert.equal((await send({ shop_login: true })).status, 200);
  assert.deepEqual(calls.map(({ p_uid, p_id, p_action, p_native }) => [p_uid, p_id, p_action, p_native]), [
    [uid, inviteId, 'preview', true],
    [uid, inviteId, 'preview', true],
    [uid, inviteId, 'accept', true],
    [uid, inviteId, 'preview', true],
    [uid, inviteId, 'accept_existing', true]
  ]);
});

test('Admin role changes to Promoter set independent status on the server', async () => {
  const { handler, queries } = setup();
  const patch = {
    action: 'query', table: 'users', operation: 'update', columns: 'uid',
    filters: [{ op: 'eq', column: 'uid', value: 'member' }]
  };
  assert.equal((await handler(request({ ...patch, values: { role: 'Promoter' } }))).status, 200);
  assert.deepEqual(queries.at(-1).calls[0], ['update', { role: 'Promoter', promoter_team_only: false }]);
  const unsafe = setup();
  assert.equal((await unsafe.handler(request({ ...patch, values: { promoter_team_only: false } }))).status, 403);
});


test('Starter denies new table setup and Basic denies new Promoter roles', async () => {
  const starter = setup({ features: { tables: false, promoters: false } });
  const table = await starter.handler(request({ action: 'table_bulk_create', count: 2, cash_limit: '1000' }));
  assert.equal((await table.json()).code, 'PLAN_TABLES_REQUIRED');
  const basic = setup({ features: { tables: true, promoters: false } });
  const promoter = await basic.handler(request({ action: 'query', table: 'users', operation: 'update', columns: 'uid',
    filters: [{ op: 'eq', column: 'uid', value: 'member' }], values: { role: 'Promoter' } }));
  assert.equal((await promoter.json()).code, 'PLAN_PROMOTERS_REQUIRED');
});

test('a linked central LINE identity enters only its own shop as the original staff member', async () => {
  const central = 'U' + 'a'.repeat(32);
  const member = 'U' + 'b'.repeat(32);
  let status = 'Active';
  const handler = makeHandler({
    env: key => ({ LINE_CHANNEL_ID_ADMIN: 'central', SUPABASE_URL: 'https://example.com',
      SUPABASE_SERVICE_ROLE_KEY: 'server-only', SAAS_PLATFORM_ADMIN_UIDS: member })[key],
    fetcher: async () => Response.json({ sub: central, aud: 'central', exp: Date.now() / 1000 + 60 }),
    createDb: () => ({
      async rpc(name, args) {
        assert.equal(name, 'resolve_shop_staff_line');
        assert.equal(args.p_admin_uid, central);
        return { data: args.p_shop === 'SHOP_005' ? member : central };
      },
      from(table) {
        const filters = {};
        const chain = { select: () => chain, eq(key,value) { filters[key] = value; return chain; },
          async maybeSingle() {
            if (table === 'shops') return { data: { status: 'active' } };
            if (table === 'platform_shop_admins') {
              assert.equal(filters.line_uid, central);
              return { data: null };
            }
            assert.equal(table, 'users');
            return { data: filters.shop_id === 'SHOP_005' && filters.uid === member
              ? { uid: member, role: 'Admin', status, member_id: 'M0018' } : null };
          } };
        return chain;
      },
    }),
  });
  const access = await handler(request({ shop_id: 'SHOP_005', uid: 'spoofed' }));
  assert.equal(access.status, 200);
  assert.deepEqual(await access.json(), {
    ok: true, staff: { uid: member, role: 'Admin', status: 'Active', member_id: 'M0018' }, can_create_shop: false,
  });
  assert.equal((await handler(request({ shop_id: 'SHOP_006' }))).status, 403);
  status = 'Inactive';
  assert.equal((await handler(request({ shop_id: 'SHOP_005' }))).status, 403);
});

test('wallet notice worker uses its own authorization and sends only queue details', async () => {
  const secret = 'a'.repeat(64);
  const retryKey = '00000000-0000-0000-0000-000000000092';
  const recipient = 'C' + 'b'.repeat(32);
  const pushes = [];
  const recorded = [];
  const calls = [];
  const handler = makeHandler({
    env: key => ({ SUPABASE_URL: 'https://example.com', SUPABASE_SERVICE_ROLE_KEY: 'server-only' })[key],
    createDb: () => ({
      async rpc(name, args) {
        calls.push(name);
        if (name === 'authorize_shop_rich_menu_worker') return { data: args.p_secret === secret };
        assert.equal(name, 'claim_shop_staff_wallet_notices');
        return { data: [{
          request_id: 17, kind: 'staff', request_type: 'ถอนเงิน', shop_id: 'SHOP_005',
          member_id: 'M0018', recipient, line_token: 'shop-only-token', retry_key: retryKey,
          display_name: 'ต้น', profile_pic: 'https://profile.line-scdn.net/test', amount: '1250.50', requested_at: '2026-12-13T18:30:00Z',
        }] };
      },
      from(table) {
        assert.equal(table, 'shop_staff_wallet_notices');
        const chain = {
          update(values) { assert.ok(values.sent_at); return chain; },
          eq(column, value) { recorded.push([column, value]); return chain; },
        };
        return chain;
      },
    }),
    fetcher: async (url, options) => {
      assert.equal(url, 'https://api.line.me/v2/bot/message/push');
      assert.equal(options.headers['X-Line-Retry-Key'], retryKey);
      pushes.push(JSON.parse(options.body));
      return new Response(null, { status: 409, headers: { 'x-line-accepted-request-id': 'accepted' } });
    },
  });
  const payload = { action: 'staff_wallet_notice_worker' };
  assert.equal((await handler(request(payload, { authorization: 'Bearer ' + 'c'.repeat(64) }))).status, 403);
  assert.deepEqual(calls, ['authorize_shop_rich_menu_worker']);
  assert.equal((await handler(request(payload, { authorization: 'Bearer ' + secret }))).status, 200);
  assert.equal(pushes.length, 1);
  assert.equal(pushes[0].to, recipient);
  const card = pushes[0].messages[0].contents;
  assert.equal(card.body.contents.find(item => item.type === 'image')?.url, 'https://profile.line-scdn.net/test');
  assert.deepEqual(card.body.contents.filter(item => item.type === 'text').map(item => item.text), [
    'รายการถอนเงินรอตรวจ', 'คำขอ #17 · SHOP005-M0018', 'ชื่อ LINE ต้น', 'ยอดเงิน ฿1,250.50',
    'ส่งคำขอ 14 ธ.ค. 2569 01:30 น. (เวลาไทย)',
  ]);
  assert.match(card.footer.contents[0].action.uri, /shop=SHOP_005&tab=pending&wallet_notice=17$/);
  assert.deepEqual(recorded, [['request_id', 17], ['kind', 'staff'], ['retry_key', retryKey]]);
});

test('opening a wallet notice posts the verified admin name with a stable retry key', async () => {
  const actor = 'U' + 'a'.repeat(32);
  const group = 'C' + 'b'.repeat(32);
  let role = 'Cashier';
  const pushes = [];
  const handler = makeHandler({
    env: key => ({ LINE_CHANNEL_ID_ADMIN: 'channel', SUPABASE_URL: 'https://example.com', SUPABASE_SERVICE_ROLE_KEY: 'server-only' })[key],
    createDb: () => ({
      from(table) {
        const rows = {
          users: { role, status: 'Active', display_name: 'ชื่อในร้าน' },
          shops: { status: 'active' },
          topup_requests: { id: 17, type: 'ถอนเงิน' },
          shop_staff_wallet_notices: { retry_key: '00000000-0000-0000-0000-000000000092' },
          shop_oa_runtime: { admin_group_id: group, line_oa_token: 'shop-token' },
        };
        const query = {
          select: () => query, eq: () => query,
          maybeSingle: async () => ({ data: rows[table] }),
        };
        return query;
      },
    }),
    fetcher: async (url, options) => {
      if (url !== 'https://api.line.me/v2/bot/message/push') {
        return Response.json({ sub: actor, name: 'แอดมินเอ', aud: 'channel', exp: Date.now() / 1000 + 60 });
      }
      pushes.push({ ...JSON.parse(options.body), key: options.headers['X-Line-Retry-Key'] });
      return new Response(null, { status: 200 });
    },
  });
  const action = { action: 'wallet_notice_open', shop_id: 'SHOP_005', request_id: '17', display_name: 'ชื่อปลอม' };
  assert.equal((await handler(request(action))).status, 403);
  assert.equal(pushes.length, 0);
  role = 'Admin';
  assert.equal((await handler(request(action))).status, 200);
  assert.equal((await handler(request(action))).status, 200);
  assert.equal(pushes[0].to, group);
  assert.equal(pushes[0].messages[0].text, 'แอดมินเอ เปิดตรวจคำขอ #17 · ถอนเงิน');
  assert.equal(pushes[0].key, pushes[1].key);
});

test('MC can pause one online side and add, edit, move, or remove table bets', async () => {
  const toggle = { shop_id: 'SHOP_005', action: 'round_set_bet_pause', round_id: 'R-1',
    expected_side: null, paused_side: 'คู่' };
  const mc = setup({ role: 'MC', rpc: async (name, args) => {
    if (name === 'correct_cash_table_bet') {
      assert.equal(args.p_shop, 'SHOP_005');
      assert.equal(args.p_actor, 'verified-user');
      assert.ok(['add', 'edit', 'move', 'remove'].includes(args.p_operation));
      return { data: 'RECORDED' };
    }
    assert.equal(name, 'set_round_bet_pause');
    assert.deepEqual(args, { p_shop: 'SHOP_005', p_round: 'R-1', p_side: 'คู่', p_expected: null });
    return { data: 'SAVED' };
  } });
  assert.equal((await mc.handler(request(toggle))).status, 200);
  mc.queries.length = 0;
  assert.equal((await mc.handler(request({ ...toggle, paused_side: 'both' }))).status, 400);

  const operator = setup({ role: 'Operator', rpc: async (name, args) => {
    assert.equal(name, 'correct_cash_table_bet');
    assert.equal(args.p_shop, 'SHOP_005');
    assert.ok(['add', 'move'].includes(args.p_operation));
    return { data: 'RECORDED' };
  } });
  assert.equal((await operator.handler(request(toggle))).status, 403);
  const correction = { shop_id: 'SHOP_005', action: 'table_correct_bet', table_no: '1', round_id: 'R-1',
    bet_id: '36baba56-4c79-454c-bfb0-dfb9a5254534', request_id: '217a106b-3fe0-4007-9e24-36cdf421735c',
    side: 'คี่', amount: '100', expected_side: 'คู่', expected_amount: '100', reason: 'ทดสอบ' };
  for (const operation of ['add', 'move', 'remove', 'edit']) {
    mc.queries.length = 0;
    assert.equal((await mc.handler(request({ ...correction, operation }))).status, 200);
  }
  for (const operation of ['add', 'move', 'edit', 'remove']) {
    operator.queries.length = 0;
    const response = await operator.handler(request({ ...correction, operation }));
    assert.equal(response.status, ['add', 'move'].includes(operation) ? 200 : 403);
  }
});

test('wallet payout requires a slip and retries LINE delivery with the same key', async () => {
  const uid = 'U' + 'a'.repeat(32);
  let recordedPath;
  let notified = false;
  let uploads = 0;
  const pushes = [];
  const handler = makeHandler({
    env: name => ({ LINE_CHANNEL_ID_ADMIN: 'channel', SUPABASE_URL: 'https://example.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY: 'server-only' })[name],
    fetcher: async (url, options) => {
      if (!String(url).endsWith('/message/push')) {
        return Response.json({ sub: uid, aud: 'channel', exp: Date.now() / 1000 + 60 });
      }
      pushes.push({ key: options.headers['X-Line-Retry-Key'], ...JSON.parse(options.body) });
      return new Response(null, { status: pushes.length === 1 ? 503 : 200 });
    },
    createDb: () => ({
      from(table) {
        const filters = {};
        let write;
        const chain = {
          select: () => chain,
          eq(key, value) { filters[key] = value; return chain; },
          update(data) { write = data; return chain; },
          async maybeSingle() {
            assert.equal(filters.shop_id, 'SHOP_005');
            if (table === 'users') return { data: { role: 'Admin', status: 'Active' } };
            if (table === 'shops') return { data: { status: 'active' } };
            if (table === 'shop_oa_runtime') return { data: { line_oa_token: 'token' } };
            assert.equal(table, 'topup_requests');
            return { data: { type: 'ถอนเงิน', status: recordedPath ? 'Approved' : 'Pending', payout_slip_path: recordedPath } };
          },
          then(resolve) {
            assert.equal(table, 'topup_requests');
            assert.equal(filters.shop_id, 'SHOP_005');
            notified = Boolean(write.payout_notified_at);
            return Promise.resolve({ error: null }).then(resolve);
          },
        };
        return chain;
      },
      storage: { from(bucket) {
        assert.equal(bucket, 'slips-private');
        return {
          async upload(path) { uploads++; assert.match(path, /^SHOP_005\/wallet-payouts\/17\//); return {}; },
          async createSignedUrl(path) { assert.equal(path, recordedPath); return { data: { signedUrl: 'https://example.org/slip.jpg' } }; },
        };
      } },
      async rpc(name, args) {
        if (name === 'resolve_shop_staff_line') return { data: uid };
        if (name === 'resolve_shop_oa_recipient') return { data: uid };
        assert.equal(name, 'record_wallet_payout');
        recordedPath ||= args.p_slip;
        return { data: { code: 'APPROVED', uid, amount: 500, slip_path: recordedPath, retry_key: 'stable',
          notified_at: notified ? new Date().toISOString() : null } };
      },
    }),
  });
  const action = { action: 'wallet_approve_withdrawal', shop_id: 'SHOP_005', request_id: '17' };
  const missing = await handler(request(action));
  assert.equal(missing.status, 400);
  assert.equal((await missing.json()).code, 'WALLET_PAYOUT_SLIP_REQUIRED');
  const first = await handler(request({ ...action, slip: '/9j/AA==' }));
  assert.deepEqual(await first.json(), { ok: true, delivery_pending: true });
  const retry = await handler(request(action));
  assert.deepEqual(await retry.json(), { ok: true, delivery_pending: false });
  assert.equal(uploads, 1);
  assert.ok(notified);
  assert.equal(pushes[0].key, pushes[1].key);
  assert.deepEqual(pushes[1].messages.map(message => message.type), ['flex', 'image']);
  assert.match(pushes[1].messages[0].contents.body.contents[1].text, /500/);
});

test('MC saves a canonical YouTube link scoped to the active shop and viewers use it directly', async () => {
  const cameraSettings = { SHOP_005: { live_video_id: '3QIGCqAwm0k', channel_id: 'UCJkaC08luEhU5EmvZbLqLTg', camera_name: 'Big Bear' } };
  const viewingLink = 'https://homefriendmassage-boop.github.io/-shrimp/shrimp-cam.html?site=SHOP_005';
  const calls = [];
  let ended = false;
  let apiKey = 'test-key';
  const handler = makeHandler({
    env: name => ({ LINE_CHANNEL_ID_ADMIN: 'channel', SUPABASE_URL: 'https://example.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY: 'server-only', YOUTUBE_DATA_API_KEY: apiKey })[name],
    async fetcher(url) {
      const target = new URL(url);
      if (target.hostname === 'api.line.me') {
        return Response.json({ sub: 'verified-user', aud: 'channel', exp: Date.now() / 1000 + 60 });
      }
      if (target.pathname === '/youtube/v3/search') {
        assert.equal(target.searchParams.get('channelId'), cameraSettings.SHOP_005.channel_id);
        return Response.json({ items: [{ id: { videoId: 'NewLive1234' } }] });
      }
      assert.equal(target.pathname, '/youtube/v3/videos');
      const id = target.searchParams.get('id');
      calls.push(id);
      const current = !ended || id === 'NewLive1234';
      return Response.json({ items: [{ snippet: { channelId: cameraSettings.SHOP_005.channel_id,
        liveBroadcastContent: current ? 'live' : 'none' }, status: { embeddable: id !== 'NewLive1234' } }] });
    },
    createDb: () => ({
      async rpc(name, args) {
        assert.equal(name, 'resolve_shop_staff_line');
        return { data: args.p_admin_uid };
      },
      from(table) {
        const filters = {};
        let update;
        return {
          update(values) { update = values; return this; },
          select() { return this; },
          eq(key, value) { filters[key] = value; return this; },
          async maybeSingle() {
            const shop = filters.shop_id;
            if (table === 'shops') return { data: { status: 'active', live_enabled: true } };
            if (table === 'users') return { data: { role: shop === 'SHOP_005' ? 'MC' : 'Operator', status: 'Active' } };
            if (table === 'shop_live_links') return { data: { live_url: viewingLink } };
            assert.equal(table, 'shop_camera_settings');
            if (update && cameraSettings[shop]) Object.assign(cameraSettings[shop], update);
            return { data: cameraSettings[shop] ?? null };
          },
        };
      },
    }),
  });
  const save = { shop_id: 'SHOP_005', target_shop_id: 'SHOP_001', action: 'staff_shop_live_link', operation: 'save' };
  assert.equal((await handler(request({ ...save, shop_id: 'SHOP_001', live_url: 'https://youtu.be/eMVa7i1unQY' }))).status, 403);
  assert.equal((await handler(request({ ...save, live_url: 'https://youtube.com.example/live/eMVa7i1unQY' }))).status, 400);
  assert.equal((await handler(request({ ...save, live_url: 'https://youtu.be/eMVa7i1unQY?si=test' }))).status, 200);
  const read = await handler(request({ ...save, operation: 'read' }));
  assert.equal((await read.json()).live_url, 'https://www.youtube.com/live/eMVa7i1unQY');
  assert.deepEqual(cameraSettings, { SHOP_005: {
    live_video_id: 'eMVa7i1unQY', channel_id: 'UCJkaC08luEhU5EmvZbLqLTg', camera_name: 'Big Bear',
  } });
  const camera = await handler(request({ action: 'public_shop_camera', shop_id: 'SHOP_005' }));
  const result = await camera.json();
  assert.equal(result.camera.live_video_id, 'eMVa7i1unQY');
  assert.equal(result.manual_live, true);
  assert.equal(result.live_status, 'online');
  assert.deepEqual(calls, ['eMVa7i1unQY']);
  ended = true;
  cameraSettings.SHOP_005.live_video_id = 'OldLive1234';
  const refresh = () => handler(request({ action: 'public_shop_camera', shop_id: 'SHOP_005' }));
  const next = await (await refresh()).json();
  assert.equal(next.camera.live_video_id, 'NewLive1234');
  assert.equal(next.automatic_live, true);
  assert.equal(next.live_status, 'unavailable');
  assert.equal(cameraSettings.SHOP_005.live_video_id, 'OldLive1234');
  apiKey = undefined;
  const fallback = await (await refresh()).json();
  assert.equal(fallback.channel_fallback, true);
  assert.equal(fallback.camera.live_video_id, null);
});

test('only a shop owner can set or clear an individual Wallet round limit', async () => {
  const writes = [];
  const handler = makeHandler({
    env: name => ({ LINE_CHANNEL_ID_ADMIN: 'channel', SUPABASE_URL: 'https://example.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY: 'server-only' })[name],
    fetcher: async () => Response.json({ sub: 'verified-user', aud: 'channel', exp: Date.now() / 1000 + 60 }),
    createDb: () => ({
      from(table) {
        const filters = {};
        let update;
        return {
          update(values) { update = values; return this; },
          select() { return this; },
          eq(key, value) { filters[key] = value; return this; },
          async maybeSingle() {
            if (table === 'shops') return { data: { status: 'active' } };
            if (filters.uid === 'verified-user') return { data: {
              role: 'Admin', status: 'Active', member_id: filters.shop_id === 'SHOP_005' ? 'M0000' : 'M0001',
            } };
            if (update) writes.push({ filters, update });
            return { data: { wallet_round_limit: update?.wallet_round_limit ?? null } };
          },
        };
      },
    }),
  });
  const payload = { action: 'staff_member_wallet_limit', operation: 'save', member_uid: 'member-a', wallet_round_limit: 1000 };
  assert.equal((await handler(request({ ...payload, shop_id: 'SHOP_001' }))).status, 403);
  assert.equal((await handler(request({ ...payload, shop_id: 'SHOP_005', wallet_round_limit: 150 }))).status, 400);
  assert.equal((await handler(request({ ...payload, shop_id: 'SHOP_005' }))).status, 200);
  assert.equal((await handler(request({ ...payload, shop_id: 'SHOP_005', wallet_round_limit: null }))).status, 200);
  assert.deepEqual(writes, [1000, null].map(value => ({
    filters: { shop_id: 'SHOP_005', uid: 'member-a' }, update: { wallet_round_limit: value },
  })));
});

test('MC receives only shop-scoped aggregate round totals in the table workspace', async () => {
  const { handler } = setup({ role: 'MC', rpc: async (name, args) => {
    assert.equal(name, 'read_staff_table_round_totals');
    assert.deepEqual(args, { p_shop: 'SHOP_005', p_round: 'R-1' });
    return { data: { even: 4000, odd: 3200 } };
  } });
  const response = await handler(request({ action: 'staff_table_round_totals', shop_id: 'SHOP_005', round_id: 'R-1', target_shop_id: 'SHOP_001' }));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { ok: true, totals: { even: 4000, odd: 3200 } });
});
