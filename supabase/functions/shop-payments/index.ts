import { readShopPlayerOverride, shopPlayerChannel, shopPlayerUrl } from '../_shared/shop-player-login.mjs';
import { createClient } from 'npm:@supabase/supabase-js@2';

export function createShopPaymentsHandler({ env, fetcher = fetch, createDb = createClient }) {
  const origin = env('WEB_ORIGIN') || 'https://homefriendmassage-boop.github.io';
  const headers = {
    'Access-Control-Allow-Origin': origin,
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Allow-Headers': 'authorization, apikey, content-type',
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store', 'Vary': 'Origin',
  };
  const reply = (data, status = 200) => new Response(JSON.stringify(data), { status, headers });
  const fail = (code, status = 400) => reply({ ok: false, code }, status);
  const uidPattern = /^U[0-9a-f]{32}$/i;
  const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
  const digits = value => typeof value === 'string' ? value.replace(/[ -]/g, '') : '';

  async function verifiedBankAccount(bank, number) {
    const key = env('THUNDER_API_KEY');
    if (!key) throw new Error('PAYMENTS_UNAVAILABLE');
    for (let page = 1; page <= 10; page++) {
      const endpoint = new URL('https://api.thunder.in.th/v2/bank-accounts');
      endpoint.search = new URLSearchParams({ bankCode: bank, page: String(page), limit: '100' }).toString();
      const result = await fetcher(endpoint, { headers: { Authorization: 'Bearer ' + key }, signal: AbortSignal.timeout(5000) });
      if (!result.ok) throw new Error('PAYMENTS_UNAVAILABLE');
      const data = (await result.json()).data;
      const rows = data?.items;
      if (!Array.isArray(rows)) throw new Error('PAYMENTS_UNAVAILABLE');
      const account = rows.find(item => item.bankCode === bank && digits(item.bankNumber) === number && item.extraVerify !== 'NAME');
      if (account) return String(account.nameTh || account.nameEn || '').trim().slice(0, 150) || null;
      if (rows.length < 100) return null;
    }
    return null;
  }

  async function sendWithdrawalReceipt(db, shop, uid, id) {
    const draft = await db.from('wallet_withdrawal_confirmations').select('amount,delivery_key,chat_receipt_sent_at')
      .eq('id', id).eq('shop_id', shop).eq('uid', uid).maybeSingle();
    if (draft.error || !draft.data) return 'RECEIPT_PENDING';
    if (draft.data.chat_receipt_sent_at) return 'ALREADY_QUEUED';
    const [target, oa] = await Promise.all([
      db.rpc('resolve_shop_oa_recipient', { p_shop: shop, p_member: uid }),
      db.from('shop_oa_runtime').select('line_oa_token').eq('shop_id', shop).maybeSingle(),
    ]);
    if (target.error || oa.error || !uidPattern.test(target.data) || !oa.data?.line_oa_token) return 'RECEIPT_PENDING';
    const amount = Number(draft.data.amount).toFixed(2);
    const sent = await fetcher('https://api.line.me/v2/bot/message/push', {
      method: 'POST',
      headers: { Authorization: 'Bearer ' + oa.data.line_oa_token, 'Content-Type': 'application/json', 'X-Line-Retry-Key': draft.data.delivery_key },
      body: JSON.stringify({ to: target.data, messages: [{
        type: 'text', text: 'ยืนยันคำขอถอนเงิน ฿' + amount + ' แล้ว\nโปรดรอร้านโอนเงินเข้าบัญชีที่แจ้งไว้',
      }] }),
      signal: AbortSignal.timeout(8000),
    });
    if (!sent.ok && !(sent.status === 409 && sent.headers.has('x-line-accepted-request-id'))) return 'RECEIPT_PENDING';
    await db.from('wallet_withdrawal_confirmations').update({ chat_receipt_sent_at: new Date().toISOString() })
      .eq('id', id).eq('shop_id', shop).eq('uid', uid).is('chat_receipt_sent_at', null);
    return 'QUEUED';
  }

  async function sendBonusStaffNotice(db, shop, uid, id) {
    const draft = await db.from('wallet_withdrawal_confirmations')
      .select('amount,wallet_kind,request_id,staff_notice_key,staff_notice_sent_at')
      .eq('id', id).eq('shop_id', shop).eq('uid', uid).maybeSingle();
    if (draft.error || !draft.data) return false;
    const item = draft.data;
    if (item.wallet_kind !== 'bonus' || item.staff_notice_sent_at) return true;
    if (!item.request_id) return false;
    const settings = await db.from('shop_oa_runtime')
      .select('line_oa_token,admin_group_id,membership_notice_recipient_uid,line_notifications_enabled,liff_id_admin')
      .eq('shop_id', shop).maybeSingle();
    if (settings.error || !settings.data?.line_oa_token || settings.data.line_notifications_enabled === false) return false;
    const config = settings.data;
    const target = /^C[0-9a-f]{32}$/i.test(config.admin_group_id || '')
      ? config.admin_group_id : config.membership_notice_recipient_uid;
    if (!target || !/^[CU][0-9a-f]{32}$/i.test(target)) return false;
    const adminLiff = config.liff_id_admin || env('MEMBERSHIP_LIFF_ID_ADMIN') || '2012454809-41EMnP1K';
    if (!/^\d+-[A-Za-z0-9]+$/.test(adminLiff)) return false;
    const url = new URL('https://liff.line.me/' + adminLiff);
    url.search = new URLSearchParams({ shop, tab: 'pending' }).toString();
    const sent = await fetcher('https://api.line.me/v2/bot/message/push', {
      method: 'POST',
      headers: { Authorization: 'Bearer ' + config.line_oa_token, 'Content-Type': 'application/json',
        'X-Line-Retry-Key': item.staff_notice_key },
      body: JSON.stringify({ to: target, messages: [{
        type: 'flex', altText: 'คำขอถอนโบนัสผู้แนะนำ', contents: {
          type: 'bubble',
          body: { type: 'box', layout: 'vertical', spacing: 'sm', contents: [
            { type: 'text', text: 'คำขอถอนโบนัสผู้แนะนำ', weight: 'bold', color: '#9D174D', wrap: true },
            { type: 'text', text: 'ยอดโอน ฿' + Number(item.amount).toFixed(2), size: 'xl', weight: 'bold' },
            { type: 'text', text: 'คำขอ #' + item.request_id + ' · ดูข้อมูลผู้รับในหน้าจัดการร้าน', wrap: true },
          ] },
          footer: { type: 'box', layout: 'vertical', contents: [{
            type: 'button', style: 'primary', color: '#9D174D',
            action: { type: 'uri', label: 'เปิดคิวถอนเงิน', uri: url.href },
          }] },
        },
      }] }), signal: AbortSignal.timeout(5000),
    });
    if (!sent.ok && !(sent.status === 409 && sent.headers.has('x-line-accepted-request-id'))) return false;
    await db.from('wallet_withdrawal_confirmations').update({ staff_notice_sent_at: new Date().toISOString() })
      .eq('id', id).eq('shop_id', shop).eq('uid', uid);
    return true;
  }

  return async request => {
    if (request.headers.get('origin') && request.headers.get('origin') !== origin) return fail('ORIGIN_INVALID', 403);
    if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers });
    if (request.method !== 'POST') return fail('METHOD_NOT_ALLOWED', 405);
    const token = request.headers.get('authorization')?.match(/^Bearer (\S{1,16000})$/i)?.[1];
    if (!token) return fail('LINE_AUTH_INVALID', 401);
    try {
      if (Number(request.headers.get('content-length')) > 4096) return fail('FORM_INVALID', 413);
      const raw = await request.text();
      if (raw.length > 4096) return fail('FORM_INVALID', 413);
      let input;
      try { input = JSON.parse(raw); } catch { return fail('FORM_INVALID'); }
      const shop = input?.shop_id;
      if (typeof shop !== 'string' || !/^SHOP_[0-9]{3,24}$/.test(shop)) return fail('SHOP_INVALID');
      const action = input?.action;
      const staff = ['settings', 'save_settings', 'destinations', 'billing_bank', 'wallet_review'].includes(action);
      if (!staff && !['receiver', 'withdraw_start', 'withdraw_confirm'].includes(action)) return fail('INVALID_ACTION');
      const shopLogin = input.shop_login === true;
      if (shopLogin && staff) return fail('SHOP_LOGIN_NOT_ALLOWED', 403);
      const url = env('SUPABASE_URL');
      const key = env('SUPABASE_SERVICE_ROLE_KEY');
      if (!url || !key) return fail('PAYMENTS_UNAVAILABLE', 503);
      const db = createDb(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
      const override = shopLogin || action === 'withdraw_start' ? await readShopPlayerOverride(db, shop) : null;
      const channel = shopLogin ? shopPlayerChannel(env, shop, override) : env(staff ? 'LINE_CHANNEL_ID_ADMIN' : 'LINE_CHANNEL_ID_PLAYER');
      if (!channel) return fail('SHOP_LOGIN_NOT_ALLOWED', 403);
      const verified = await fetcher('https://api.line.me/oauth2/v2.1/verify', {
        method: 'POST', body: new URLSearchParams({ id_token: token, client_id: channel }),
        signal: AbortSignal.timeout(8000),
      });
      if (!verified.ok) return fail('LINE_AUTH_INVALID', 401);
      const claims = await verified.json();
      if (!uidPattern.test(claims.sub) || claims.aud !== channel || !(Number(claims.exp) * 1000 > Date.now())) return fail('LINE_AUTH_INVALID', 401);
      let uid = claims.sub;
      if (shopLogin) {
        const mapped = await db.rpc('resolve_shop_oa_member', { p_shop: shop, p_oa_uid: uid });
        if (mapped.error || !uidPattern.test(mapped.data)) return fail('PLAYER_ACCESS_REQUIRED', 403);
        uid = mapped.data;
      } else if (staff) {
        const mapped = await db.rpc('resolve_shop_staff_line', { p_shop: shop, p_admin_uid: uid });
        if (mapped.error) return fail('PAYMENTS_UNAVAILABLE', 503);
        uid = mapped.data || uid;
      }
      const [member, store] = await Promise.all([
        db.from('users').select('role,status,member_id,credit_balance,commission_balance,backer_wallet').eq('shop_id', shop).eq('uid', uid).maybeSingle(),
        db.from('shops').select('status').eq('shop_id', shop).maybeSingle(),
      ]);
      if (member.error || store.error) return fail('PAYMENTS_UNAVAILABLE', 503);
      if (member.data?.status !== 'Active') return fail('MEMBERSHIP_REQUIRED', 403);
      if (staff) {
        const roles = ['destinations', 'wallet_review'].includes(action) ? ['Admin', 'Superadmin', 'Operator'] : ['Admin', 'Superadmin'];
        if (!roles.includes(member.data.role)) return fail('ADMIN_REQUIRED', 403);
      } else {
        if (String(store.data?.status).toLowerCase() !== 'active') return fail('SHOP_NOT_AVAILABLE', 403);
        const approved = await db.from('membership_applications').select('member_id').eq('shop_id', shop)
          .eq('line_uid', uid).eq('state', 'Approved').maybeSingle();
        if (approved.error || approved.data?.member_id !== member.data.member_id) return fail('PLAYER_ACCESS_REQUIRED', 403);
      }
      if (action === 'billing_bank') {
        if (member.data.member_id !== 'M0000' || !uuid.test(input.order_id)) return fail('OWNER_REQUIRED', 403);
        const [order, receiver] = await Promise.all([
          db.from('platform_billing_orders').select('id').eq('shop_id', shop).eq('id', input.order_id).maybeSingle(),
          db.from('platform_billing_receiver').select('verified_bank_number').eq('enabled', true)
            .eq('transfer_number', digits(input.transfer_number)).maybeSingle(),
        ]);
        if (order.error || receiver.error || !order.data || !receiver.data) return fail('PAYMENTS_UNAVAILABLE', 409);
        return reply({ ok: true, bank_account: receiver.data.verified_bank_number });
      }
      if (action === 'settings' || action === 'receiver') {
        const profile = await db.from('shop_payment_profiles').select('bank_code,bank_number,account_name,promptpay')
          .eq('shop_id', shop).maybeSingle();
        if (profile.error) return fail('PAYMENTS_UNAVAILABLE', 503);
        return reply({ ok: true, receiver: profile.data });
      }
      const bank = input.destination_kind === 'promptpay' && action === 'withdraw_start' ? '000' : input.bank_code;
      const number = digits(input.bank_number);
      if (action === 'save_settings') {
        const promptpay = digits(input.promptpay);
        if (typeof bank !== 'string' || !/^\d{3}$/.test(bank) || !/^\d{6,20}$/.test(number) ||
            !/^(0\d{9}|\d{13}|\d{15})$/.test(promptpay)) return fail('RECEIVER_INVALID');
        const [registered, platform, duplicateProxy] = await Promise.all([
          db.from('wallet_receiving_accounts').select('shop_id').eq('bank_code', bank).eq('bank_number', number).maybeSingle(),
          db.from('platform_billing_receiver').select('transfer_number')
            .or('and(verified_bank_code.eq.' + bank + ',verified_bank_number.eq.' + number + '),transfer_number.eq.' + promptpay).limit(1),
          db.from('shop_payment_profiles').select('shop_id').eq('promptpay', promptpay).neq('shop_id', shop).limit(1),
        ]);
        if (registered.error || platform.error || duplicateProxy.error) return fail('PAYMENTS_UNAVAILABLE', 503);
        if ((registered.data && registered.data.shop_id !== shop) || platform.data.length || duplicateProxy.data.length) {
          return fail('RECEIVER_CONFLICT', 409);
        }
        let name = await verifiedBankAccount(bank, number);
        if (!name) {
          const nameTh = typeof input.name_th === 'string' ? input.name_th.trim() : '';
          const nameEn = typeof input.name_en === 'string' ? input.name_en.trim() : '';
          const type = input.account_type;
          if (!nameTh || !nameEn || nameTh.length > 150 || nameEn.length > 150 || !['NATURAL', 'JURISTIC'].includes(type)) {
            return fail('RECEIVER_DETAILS_REQUIRED', 409);
          }
          const created = await fetcher('https://api.thunder.in.th/v2/bank-accounts', {
            method: 'POST',
            headers: { Authorization: 'Bearer ' + env('THUNDER_API_KEY'), 'Content-Type': 'application/json' },
            body: JSON.stringify({ bankCode: bank, bankNumber: number, nameTh, nameEn, type }),
            signal: AbortSignal.timeout(6000),
          });
          if (!created.ok && created.status !== 409) return fail('THUNDER_ACCOUNT_SETUP_FAILED', 422);
          // Read again so a retry can recover from a successful create followed by a failed local save.
          name = await verifiedBankAccount(bank, number);
          if (!name) return fail('THUNDER_ACCOUNT_SETUP_FAILED', 409);
        }
        const saved = await db.rpc('set_shop_payment_profile', {
          p_shop: shop, p_bank: bank, p_number: number, p_name: name, p_promptpay: promptpay,
        });
        if (saved.error || saved.data !== 'SAVED') return fail(saved.data || 'PAYMENTS_UNAVAILABLE', 409);
        return reply({ ok: true, account_name: name });
      }
      if (action === 'destinations') {
        const pending = await db.from('topup_requests').select('withdrawal_confirmation_id')
          .eq('shop_id', shop).eq('status', 'Pending').not('withdrawal_confirmation_id', 'is', null);
        if (pending.error) return fail('PAYMENTS_UNAVAILABLE', 503);
        const ids = pending.data.map(item => item.withdrawal_confirmation_id);
        if (!ids.length) return reply({ ok: true, destinations: [] });
        const found = await db.from('wallet_withdrawal_confirmations').select('request_id,bank_code,bank_number,recipient_name,destination_kind')
          .eq('shop_id', shop).in('id', ids);
        if (found.error) return fail('PAYMENTS_UNAVAILABLE', 503);
        return reply({ ok: true, destinations: found.data });
      }
      if (action === 'wallet_review') {
        if (!Number.isInteger(input.request_id) || input.request_id < 1 || input.request_id > 2147483647) {
          return fail('WALLET_REQUEST_INVALID');
        }
        const pending = await db.from('topup_requests').select('wallet_slip_id,uid')
          .eq('shop_id', shop).eq('id', input.request_id).eq('status', 'Pending').maybeSingle();
        if (pending.error) return fail('PAYMENTS_UNAVAILABLE', 503);
        if (!pending.data?.wallet_slip_id) return fail('REQUEST_NOT_PENDING', 409);

        const review = await db.from('slip_verifications').select('claimed_amount,slip_amount,error_code,storage_path,transaction_ref')
          .eq('shop_id', shop).eq('uid', pending.data.uid).eq('id', pending.data.wallet_slip_id)
          .eq('status', 'ReviewRequired').maybeSingle();
        if (review.error || !review.data?.storage_path) return fail('PAYMENTS_UNAVAILABLE', 503);
        const signed = await db.storage.from('slips-private').createSignedUrl(review.data.storage_path, 300);
        if (signed.error || !signed.data?.signedUrl) return fail('PAYMENTS_UNAVAILABLE', 503);
        return reply({ ok: true, review: {
          claimed_amount: review.data.claimed_amount, slip_amount: review.data.slip_amount,
          reason: review.data.error_code, transaction_ref: review.data.transaction_ref, image_url: signed.data.signedUrl,
        } });
      }
      if (action === 'withdraw_confirm') {
        if (typeof input.confirmation_id !== 'string' || !uuid.test(input.confirmation_id)) return fail('WITHDRAWAL_INVALID');
        const result = await db.rpc('confirm_wallet_withdrawal', { p_shop: shop, p_uid: uid, p_id: input.confirmation_id });
        if (result.error || result.data !== 'QUEUED') return fail(result.data || 'PAYMENTS_UNAVAILABLE', 409);
        const [code, staffNotified] = await Promise.all([
          sendWithdrawalReceipt(db, shop, uid, input.confirmation_id).catch(() => 'RECEIPT_PENDING'),
          sendBonusStaffNotice(db, shop, uid, input.confirmation_id).catch(() => false),
        ]);
        return reply({ ok: true, code, staff_notified: staffNotified });
      }
      const amount = input.amount;
      const walletKind = input.wallet_kind ?? 'cash';
      const bonus = walletKind === 'bonus';
      const destination = input.destination_kind ?? 'bank';
      const name = typeof input.recipient_name === 'string' ? input.recipient_name.trim() : null;
      const validDestination = destination === 'promptpay'
        ? bonus && /^(0\d{9}|\d{13}|\d{15})$/.test(number)
        : destination === 'bank' && typeof bank === 'string' && bank !== '000'
          && /^\d{3}$/.test(bank) && /^\d{6,20}$/.test(number);
      if (typeof amount !== 'string' || !/^\d{1,9}(\.\d{1,2})?$/.test(amount) ||
          !['cash','bonus'].includes(walletKind) || !validDestination ||
          (name !== null && (!name || name.length > 120 || /[\r\n]/.test(name))) ||
          (input.destination_kind != null && !name)) return fail('WITHDRAWAL_INVALID');
      if (Number(amount) < 100) return fail('WALLET_MINIMUM');
      if (Number(amount) % 100 !== 0) return fail('WITHDRAWAL_WHOLE_HUNDREDS');
      const rules = await db.rpc('check_wallet_withdrawal_rules', {
        p_shop: shop, p_uid: uid, p_kind: walletKind, p_amount: amount,
      });
      if (rules.error || !rules.data) return fail('PAYMENTS_UNAVAILABLE', 503);
      if (rules.data !== 'ALLOWED') return fail(rules.data, 409);
      const amountCents = Math.round(Number(amount) * 100);
      const feeCents = bonus ? Math.round(amountCents / 10) : 0;
      const balance = bonus ? member.data.commission_balance
        : member.data.role === 'Backer' ? member.data.backer_wallet : member.data.credit_balance;
      if (amountCents + feeCents > Math.round(Number(balance || 0) * 100)) return fail('WALLET_INSUFFICIENT_BALANCE', 409);
      const [target, oa] = await Promise.all([
        db.rpc('resolve_shop_oa_recipient', { p_shop: shop, p_member: uid }),
        db.from('shop_oa_runtime').select('line_oa_token').eq('shop_id', shop).maybeSingle(),
      ]);
      if (target.error || oa.error || !uidPattern.test(target.data) || !oa.data?.line_oa_token) return fail('LINE_OA_LINK_REQUIRED', 409);
      const deliveryKey = input.delivery_key;
      if (typeof deliveryKey !== 'string' || !uuid.test(deliveryKey)) return fail('WITHDRAWAL_INVALID');
      const draft = await db.from('wallet_withdrawal_confirmations').upsert({
        delivery_key: deliveryKey, shop_id: shop, uid, amount, bank_code: bank, bank_number: number, wallet_kind: walletKind,
        recipient_name: name, destination_kind: destination,
      }, { onConflict: 'shop_id,delivery_key', ignoreDuplicates: true });
      if (draft.error) return fail('PAYMENTS_UNAVAILABLE', 503);
      const stored = await db.from('wallet_withdrawal_confirmations').select('id,amount,bank_code,bank_number,expires_at,wallet_kind,recipient_name,destination_kind')
        .eq('delivery_key', deliveryKey).eq('shop_id', shop).eq('uid', uid).maybeSingle();
      if (stored.error || Number(stored.data?.amount) !== Number(amount) ||
          stored.data?.wallet_kind !== walletKind || stored.data?.destination_kind !== destination ||
          stored.data?.recipient_name !== name || stored.data?.bank_code !== bank || stored.data?.bank_number !== number ||
          !(Date.parse(stored.data.expires_at) > Date.now())) return fail('WITHDRAWAL_INVALID', 409);
      const link = new URL(shopPlayerUrl(env, shop, override));
      link.searchParams.set('shop', shop);
      link.searchParams.set('withdraw_confirm', stored.data.id);
      const total = Number(amount).toLocaleString('th-TH', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
      const sent = await fetcher('https://api.line.me/v2/bot/message/push', {
        method: 'POST', headers: { Authorization: 'Bearer ' + oa.data.line_oa_token, 'Content-Type': 'application/json', 'X-Line-Retry-Key': stored.data.id },
        body: JSON.stringify({ to: target.data, messages: [{
          type: 'flex', altText: 'ยืนยันคำขอถอนเงิน', contents: {
            type: 'bubble', body: { type: 'box', layout: 'vertical', spacing: 'sm', contents: [
              { type: 'text', text: 'ยืนยันคำขอถอนเงิน', weight: 'bold', size: 'lg' },
              { type: 'text', text: 'ยอดรับ ฿' + total + ' · ' + (destination === 'promptpay' ? 'พร้อมเพย์' : 'บัญชี') + ' ลงท้าย ' + number.slice(-4), wrap: true },
              ...(name ? [{ type: 'text', text: 'ผู้รับ ' + name, wrap: true }] : []),
              ...(bonus ? [{ type: 'text', text: 'ค่าบริการ ฿' + (feeCents / 100).toFixed(2) +
                ' · หักโบนัสรวม ฿' + ((amountCents + feeCents) / 100).toFixed(2), wrap: true }] : []),
              { type: 'text', text: 'กดยืนยันเพื่อส่งเข้าคิวรอโอนเงิน', wrap: true },
            ] }, footer: { type: 'box', layout: 'vertical', contents: [
              { type: 'button', style: 'primary', action: { type: 'uri', label: 'ยืนยันถอนเงิน', uri: link.href } },
            ] },
          },
        }] }), signal: AbortSignal.timeout(8000),
      });
      if (!sent.ok && !(sent.status === 409 && sent.headers.has('x-line-accepted-request-id'))) return fail('LINE_CONFIRM_UNAVAILABLE', 502);
      return reply({ ok: true, code: 'LINE_CONFIRM_SENT' });
    } catch {
      return fail('PAYMENTS_UNAVAILABLE', 503);
    }
  };
}

Deno.serve(createShopPaymentsHandler({ env: name => Deno.env.get(name) }));
