import { createClient } from 'npm:@supabase/supabase-js@2';

const imageTypes = new Map([['image/jpeg','jpg'],['image/png','png'],['image/webp','webp']]);
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const amountPattern = /^\d{1,9}(?:\.\d{1,2})?$/;

export function verifiedTransfer(payload, total, profile, accounts, now = Date.now()) {
  const slip = payload?.success === true ? payload.data : null;
  const ref = slip?.rawSlip?.transRef?.trim();
  const time = Date.parse(slip?.rawSlip?.date);
  if (slip?.isDuplicate) return { review_code: 'TABLE_PAYMENT_DUPLICATE' };
  if (!ref || ref.length > 160 || !Number.isFinite(time) || time > now + 60000 ||
      slip.amountInSlip !== total || slip.isAmountMatched !== true) return { review_code: 'SLIP_AMOUNT_OR_REFERENCE' };
  const raw = slip.rawSlip.receiver;
  const rawBank = raw?.bank?.id;
  const matched = slip.matchedAccount;
  const bank = matched ? matched.bank?.code : rawBank;
  const number = String(matched ? matched.bankNumber ?? '' :
    raw?.account?.bank?.type === 'BANKAC' ? raw.account.bank.account ?? '' : '').replace(/[ -]/g,'');
  const proxy = raw?.account?.proxy;
  const proxyNumber = String(proxy?.account ?? '').replace(/[ -]/g,'');
  const normalizedProxy = proxy?.type === 'MSISDN' ? proxyNumber.replace(/^(?:\+66|0066|66)(?=\d{9}$)/,'0') : proxyNumber;
  const promptPayMatch = !matched && ['MSISDN','NATID','EWALLETID'].includes(proxy?.type) &&
    normalizedProxy && normalizedProxy === profile?.promptpay && (!rawBank || rawBank === '000' || rawBank === profile.bank_code);
  const receiver = accounts.find(account =>
    ((/^\d{6,20}$/.test(number) && account.bank_code === bank && account.bank_number === number) ||
      (promptPayMatch && account.bank_code === profile.bank_code && account.bank_number === profile.bank_number)) &&
    Number.isFinite(Date.parse(account.auto_credit_from)) && Date.parse(account.auto_credit_from) <= Math.min(time,now));
  return receiver ? { bank_ref: ref } : { review_code: 'SLIP_RECEIVER_UNCONFIRMED' };
}

export function makeTablePayments({ env, fetcher = fetch, createDb = createClient }) {
  const origin = env('WEB_ORIGIN') || 'https://homefriendmassage-boop.github.io';
  const url = env('SUPABASE_URL')?.replace(/\/$/,'');
  const key = env('SUPABASE_SERVICE_ROLE_KEY');
  const headers = {
    'Access-Control-Allow-Origin': origin,
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Allow-Headers': 'authorization, apikey, content-type',
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Vary': 'Origin',
  };
  const reply = (body,status=200) => Response.json(body,{status,headers});
  const fail = (code,status=400) => reply({ok:false,code},status);

  return async req => {
    if (req.method === 'OPTIONS') return new Response(null,{headers});
    if (req.method !== 'POST') return fail('METHOD_NOT_ALLOWED',405);
    if (req.headers.get('origin') && req.headers.get('origin') !== origin) return fail('ORIGIN_NOT_ALLOWED',403);
    if (!url || !key) return fail('TABLE_PAYMENT_UNAVAILABLE',503);
    const authorization = req.headers.get('authorization');
    if (!/^Bearer \S+$/i.test(authorization || '')) return fail('LINE_AUTH_INVALID',401);
    if (Number(req.headers.get('content-length')) > 4_300_000) return fail('IMAGE_INVALID',413);
    try {
      const form = req.headers.get('content-type')?.startsWith('multipart/form-data') ? await req.formData() : null;
      const input = form ? JSON.parse(String(form.get('payload'))) : await req.json();
      const photo = form?.get('image');
      const { shop_id: shop, action } = input ?? {};
      if (typeof shop !== 'string' || !/^SHOP_[0-9]{3,24}$/.test(shop) ||
          !['setup','submit','report','approve','reject','reimburse','clear','image'].includes(action)) return fail('TABLE_PAYMENT_INVALID');
      const access = await fetcher(url+'/functions/v1/admin-api',{
        method:'POST',headers:{Authorization:authorization,apikey:env('SUPABASE_ANON_KEY')||'','Content-Type':'application/json'},
        body:JSON.stringify({action:'access',shop_id:shop}),signal:AbortSignal.timeout(10000),
      });
      const identity = await access.json().catch(()=>null);
      const staff = identity?.staff;
      if (!access.ok || identity?.ok !== true) {
        return [401,403].includes(access.status) ? fail(identity?.code || 'ADMIN_REQUIRED',access.status) : fail('TABLE_PAYMENT_UNAVAILABLE',503);
      }
      if (staff?.shop_id !== shop || staff.status !== 'Active' || !staff.uid ||
          !['Admin','Superadmin','Cashier','Operator'].includes(staff.role) ||
          (staff.role === 'Operator' && !['setup','submit'].includes(action))) return fail('ADMIN_REQUIRED',403);
      const db = createDb(url,key,{auth:{persistSession:false,autoRefreshToken:false}});
      const bucket = db.storage.from('slips-private');
      if (action === 'setup') {
        const [profile,rounds,ready] = await Promise.all([
          db.from('shop_payment_profiles').select('promptpay,account_name').eq('shop_id',shop).maybeSingle(),
          db.from('rounds').select('round_id').eq('shop_id',shop).eq('status','Ended').order('created_at',{ascending:false}).limit(30),
          db.rpc('staff_table_payment',{p_shop:shop,p_actor:staff.uid,p_action:'setup',p_data:{}}),
        ]);
        if (['PGRST202','42883'].includes(ready.error?.code)) return fail('TABLE_PAYMENT_NOT_INSTALLED',503);
        if (profile.error || rounds.error || ready.error || ready.data?.code !== 'READY') return fail('TABLE_PAYMENT_UNAVAILABLE',503);
        return reply({ok:true,profile:profile.data,rounds:rounds.data});
      }
      if (action === 'image') {
        if (typeof input.path !== 'string' || !input.path.startsWith(shop+'/table-payments/') ||
            !/^SHOP_\d+\/table-payments\/[0-9a-f-]+\/(?:submit|reimburse)-[0-9a-f]{64}\.(?:jpg|png|webp)$/i.test(input.path)) return fail('IMAGE_INVALID');
        const {data,error} = await bucket.createSignedUrl(input.path,120);
        return error ? fail('IMAGE_UNAVAILABLE',404) : reply({ok:true,url:data.signedUrl});
      }
      const data: Record<string,unknown> = { id: input.id, round_id: input.round_id };
      if (['submit','approve','reject','reimburse'].includes(action) &&
          (typeof input.id !== 'string' || !uuid.test(input.id))) return fail('TABLE_PAYMENT_INVALID');
      if (action === 'submit') {
        const { method, direction, table_no, allocations } = input;
        if (!['cash','transfer','advance'].includes(method) || !['deposit','withdraw'].includes(direction) ||
            (method === 'advance' && direction !== 'withdraw') || typeof table_no !== 'string' || !/^\d{1,8}$/.test(table_no) ||
            typeof input.round_id !== 'string' || !input.round_id || input.round_id.length > 100 ||
            !Array.isArray(allocations) || allocations.length < 1 || allocations.length > 36 ||
            allocations.some(a=> typeof a?.table_no !== 'string' || !/^\d{1,8}$/.test(a.table_no) ||
              typeof a.amount !== 'string' || !amountPattern.test(a.amount) || Number(a.amount) <= 0) ||
            new Set(allocations.map(a=>a.table_no)).size !== allocations.length) return fail('TABLE_PAYMENT_INVALID');
        Object.assign(data,{method,direction,table_no,allocations:allocations.map(a=>({table_no:a.table_no,amount:a.amount}))});
      }
      if (['approve','reimburse'].includes(action)) {
        if (typeof input.bank_ref !== 'string' || !input.bank_ref.trim() || input.bank_ref.trim().length > 160) {
          return fail('TABLE_PAYMENT_REFERENCE_REQUIRED');
        }
        data.bank_ref = input.bank_ref.trim();
      }
      if (action === 'clear') {
        if (typeof input.staff_uid !== 'string' || !Array.isArray(input.entry_ids) ||
            !input.entry_ids.every(id=> typeof id === 'string' && uuid.test(id)) ||
            typeof input.counted_cash !== 'string' ||
            !/^-?\d{1,12}(?:\.\d{1,2})?$/.test(input.counted_cash)) return fail('TABLE_PAYMENT_INVALID');
        Object.assign(data,{staff_uid:input.staff_uid,entry_ids:input.entry_ids,counted_cash:input.counted_cash});
      }
      const needsImage = action === 'reimburse' || (action === 'submit' && input.method !== 'cash');
      if (needsImage) {
        if (!(photo instanceof File) || !imageTypes.has(photo.type) || !photo.size || photo.size > 4_194_304) return fail('IMAGE_INVALID');
        const digest = await crypto.subtle.digest('SHA-256',await photo.arrayBuffer());
        const hash = Array.from(new Uint8Array(digest),b=>b.toString(16).padStart(2,'0')).join('');
        const path = shop+'/table-payments/'+input.id+'/'+action+'-'+hash+'.'+imageTypes.get(photo.type);
        const upload = await bucket.upload(path,photo,{contentType:photo.type,upsert:true});
        if (upload.error) return fail('IMAGE_UNAVAILABLE',503);
        Object.assign(data,{image_path:path,image_hash:hash});
        if (action === 'submit' && input.method === 'transfer' && input.direction === 'deposit') {
          data.review_code = 'SLIP_NOT_VERIFIED';
          const thunder = env('THUNDER_API_KEY');
          if (thunder) try {
            const total = input.allocations.reduce((cents,a)=>cents+Math.round(Number(a.amount)*100),0)/100;
            const verify = new FormData();
            verify.set('image',photo);
            verify.set('matchAccount','true');
            verify.set('matchAmount',String(total));
            verify.set('checkDuplicate','false');
            const [response,profile,accounts] = await Promise.all([
              fetcher('https://api.thunder.in.th/v2/verify/bank',{
                method:'POST',headers:{Authorization:'Bearer '+thunder},body:verify,signal:AbortSignal.timeout(12000),
              }),
              db.from('shop_payment_profiles').select('promptpay,bank_code,bank_number').eq('shop_id',shop).maybeSingle(),
              db.from('wallet_receiving_accounts').select('bank_code,bank_number,auto_credit_from').eq('shop_id',shop).eq('enabled',true),
            ]);
            if (response.ok && !profile.error && !accounts.error) {
              Object.assign(data,verifiedTransfer(await response.json(),total,profile.data,accounts.data ?? []));
              if (data.bank_ref) delete data.review_code;
            }
          } catch { /* keep the submission for manual review */ }
        }
      }
      const {data:out,error} = await db.rpc('staff_table_payment',{p_shop:shop,p_actor:staff.uid,p_action:action,p_data:data});
      if (error) {
        const code = error.code === 'P0001' && /^[A-Z][A-Z0-9_]+$/.test(error.message) ? error.message : 'TABLE_PAYMENT_UNAVAILABLE';
        return fail(code,code === 'ADMIN_REQUIRED' ? 403 : code === 'TABLE_PAYMENT_UNAVAILABLE' ? 503 : 409);
      }
      return reply({ok:true,...out});
    } catch {
      return fail('TABLE_PAYMENT_UNAVAILABLE',503);
    }
  };
}

Deno.serve(makeTablePayments({env:name=>Deno.env.get(name)}));
