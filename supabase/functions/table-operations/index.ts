import { createClient } from 'npm:@supabase/supabase-js@2';

export function makeTableOperations({ env, fetcher = fetch, createDb = createClient }) {
  const origin = env('WEB_ORIGIN') || 'https://homefriendmassage-boop.github.io';
  const headers = {
    'Access-Control-Allow-Origin': origin,
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
    'Cache-Control': 'no-store',
    'Content-Type': 'application/json; charset=utf-8',
    'Vary': 'Origin',
  };
  const reply = (body, status = 200) => new Response(JSON.stringify(body), { status, headers });
  const fail = (code, status = 400) => reply({ ok: false, code }, status);
  const key = env('SUPABASE_SERVICE_ROLE_KEY');
  const url = env('SUPABASE_URL')?.replace(/\/$/, '');
  const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
  const isSide = value => value === 'คู่' || value === 'คี่';
  return async req => {
    if (req.method === 'OPTIONS') return new Response(null, { headers });
    if (req.method !== 'POST') return fail('METHOD_NOT_ALLOWED', 405);
    if (req.headers.get('origin') && req.headers.get('origin') !== origin) return fail('ORIGIN_NOT_ALLOWED', 403);
    if (!url || !key) return fail('TABLE_OPERATIONS_CONFIG_MISSING', 503);
    const token = req.headers.get('authorization');
    if (!token?.startsWith('Bearer ')) return fail('LINE_AUTH_INVALID', 401);
    const raw = await req.text();
    if (raw.length > 4096) return fail('REQUEST_TOO_LARGE', 413);
    let input;
    try { input = JSON.parse(raw); } catch { return fail('INVALID_JSON'); }
    if (!input || typeof input !== 'object' || Array.isArray(input)) return fail('INVALID_JSON');
    const { action, shop_id: shop, table_no: table, day } = input;
    if (typeof shop !== 'string' || !/^[\w-]{1,80}$/.test(shop) ||
        (action !== 'hidden_tables' && (typeof table !== 'string' || !/^\d{1,8}$/.test(table)))) return fail('TABLE_INVALID');
    if (!['history','mc_correction','manage_table','hidden_tables'].includes(action)) return fail('INVALID_ACTION');
    if (action === 'history') {
      if (typeof day !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(day)) return fail('TABLE_DATE_INVALID');
      const date = new Date(day + 'T00:00:00Z');
      if (!Number.isFinite(date.getTime()) || date.toISOString().slice(0, 10) !== day) return fail('TABLE_DATE_INVALID');
    }
    try {
      // Reuse the project's LINE verification and shop-scoped staff mapping.
      const access = await fetcher(url + '/functions/v1/admin-api', {
        method: 'POST',
        headers: { Authorization: token, apikey: env('SUPABASE_ANON_KEY') || '', 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: 'access', shop_id: shop }),
        signal: AbortSignal.timeout(12000),
      });
      const identity = await access.json().catch(() => null);
      const staff = identity?.staff;
      if (!access.ok || identity?.ok !== true) {
        return access.status === 401 || access.status === 403
          ? fail(identity?.code || 'ADMIN_REQUIRED', access.status) : fail('TABLE_ACCESS_UNAVAILABLE', 503);
      }
      const roles = {
        history: ['Admin','Superadmin','Cashier','Operator'],
        mc_correction: ['MC'],
        manage_table: ['Admin','Superadmin','MC'],
        hidden_tables: ['Admin','Superadmin','Cashier','Operator','MC'],
      }[action];
      if (staff?.shop_id !== shop || staff.status !== 'Active' || !roles.includes(staff.role) || !staff.uid) {
        return fail('ADMIN_REQUIRED', 403);
      }
      const db = createDb(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
      if (action === 'history') {
        const { data, error } = await db.rpc('cash_table_history', { p_shop: shop, p_table: table, p_day: day });
        return error ? fail('TABLE_HISTORY_UNAVAILABLE', 500) : reply({ ok: true, entries: data });
      }
      if (action === 'hidden_tables') {
        const { data, error } = await db.from('tables').select('table_no').eq('shop_id', shop)
          .eq('is_hidden', true).is('archived_at', null).is('parent_table_no', null);
        return error ? fail('TABLE_MANAGEMENT_UNAVAILABLE', 500) : reply({ ok: true, tables: data.map(row => row.table_no) });
      }
      if (action === 'manage_table') {
        const { operation, name, cash_limit } = input;
        if (!['add','rename','remove','hide','show','open','close','set_limit'].includes(operation) ||
            (name != null && (typeof name !== 'string' || name.trim().length > 40)) ||
            (cash_limit != null && (!['add','set_limit'].includes(operation) || typeof cash_limit !== 'string' ||
              !/^\d{1,9}(?:\.\d{1,2})?$/.test(cash_limit) || Number(cash_limit) <= 0))) return fail('TABLE_INVALID');
        const { data, error } = await db.rpc('manage_staff_table', {
          p_shop: shop, p_actor: staff.uid, p_table: table, p_operation: operation,
          p_name: name?.trim() || null, p_limit: cash_limit ?? null,
        });
        if (error) {
          console.error('manage_staff_table failed', { operation, code: error.code });
          if (error.code === 'PGRST202' || error.code === '42883') return fail('TABLE_MANAGEMENT_SQL_REQUIRED', 503);
          if (error.code === '42501') return fail('TABLE_MANAGEMENT_PERMISSION', 500);
          if (error.message === 'CASH_TABLE_OPEN_BALANCE') return fail('CASH_TABLE_OPEN_BALANCE', 409);
          return fail('TABLE_MANAGEMENT_UNAVAILABLE', 500);
        }
        if (data !== 'OK') return fail(data || 'TABLE_MANAGEMENT_UNAVAILABLE', data === 'ADMIN_REQUIRED' ? 403 : 409);
        return reply({ ok: true });
      }
      const { operation, request_id, bet_id, round_id, reason, side, expected_side, expected_amount } = input;
      if (!['move','remove'].includes(operation) || typeof request_id !== 'string' || !uuid.test(request_id) ||
          typeof bet_id !== 'string' || !uuid.test(bet_id) || typeof round_id !== 'string' || !round_id || round_id.length > 100 ||
          typeof reason !== 'string' || !reason.trim() || reason.trim().length > 300 || !isSide(expected_side) ||
          typeof expected_amount !== 'string' || !/^\d{1,9}(?:\.\d{1,2})?$/.test(expected_amount) || Number(expected_amount) <= 0 ||
          (operation === 'move' && (!isSide(side) || side === expected_side))) return fail('BET_INVALID');
      const { data, error } = await db.rpc('correct_cash_table_bet', {
        p_shop: shop, p_actor: staff.uid, p_round: round_id, p_table: table, p_request: request_id,
        p_bet: bet_id, p_operation: operation, p_reason: reason.trim(),
        p_side: operation === 'move' ? side : null, p_amount: operation === 'move' ? expected_amount : null,
        p_expected_side: expected_side, p_expected_amount: expected_amount,
      });
      if (error) return fail('BET_UNAVAILABLE', 500);
      if (data !== 'RECORDED') return fail(data || 'BET_UNAVAILABLE', data === 'ADMIN_REQUIRED' ? 403 : 409);
      return reply({ ok: true });
    } catch {
      return fail('TABLE_ACCESS_UNAVAILABLE', 503);
    }
  };
}

Deno.serve(makeTableOperations({ env: name => Deno.env.get(name) }));
