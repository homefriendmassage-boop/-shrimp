begin;

create table if not exists shop_finance_private.table_payment_entries (
  shop_id text not null,
  id uuid not null,
  physical_table text not null,
  round_id text not null,
  actor_uid text not null,
  actor_name text not null,
  direction text not null check (direction in ('deposit','withdraw')),
  method text not null check (method in ('cash','transfer','advance')),
  allocations jsonb not null,
  amount numeric not null check (amount > 0),
  status text not null default 'pending' check (status in ('pending','posted','rejected')),
  image_path text,
  image_hash text,
  bank_ref text,
  review_code text,
  reviewed_by text,
  reviewed_at timestamptz,
  reimbursed_by text,
  reimbursed_at timestamptz,
  reimbursement_path text,
  reimbursement_ref text,
  cleared_at timestamptz,
  cleared_by text,
  created_at timestamptz not null default now(),
  primary key (shop_id,id)
);
create index if not exists table_payment_round_idx on shop_finance_private.table_payment_entries(shop_id,round_id,actor_uid);
create unique index if not exists posted_table_payment_hash on shop_finance_private.table_payment_entries(image_hash)
  where status='posted' and image_hash is not null;
alter table shop_finance_private.table_payment_entries enable row level security;

create table if not exists shop_finance_private.table_payment_bank_refs (
  bank_ref text primary key,
  shop_id text not null,
  entry_id uuid not null
);
alter table shop_finance_private.table_payment_bank_refs enable row level security;

create table if not exists shop_finance_private.table_payment_cash_counts (
  id bigint generated always as identity primary key,
  shop_id text not null,
  round_id text not null,
  staff_uid text not null,
  cashier_uid text not null,
  entry_ids uuid[] not null,
  expected_cash numeric not null,
  counted_cash numeric not null,
  created_at timestamptz not null default now()
);
alter table shop_finance_private.table_payment_cash_counts enable row level security;

create or replace function shop_finance_private.guard_wallet_table_bank_ref()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if nullif(btrim(new.transaction_ref),'') is null then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('table-wallet-slip:' || btrim(new.transaction_ref),0));
  if exists (select 1 from shop_finance_private.table_payment_bank_refs r where r.bank_ref=btrim(new.transaction_ref)) then
    raise unique_violation using message='Slip already recorded for a table payment';
  end if;
  return new;
end;
$$;
drop trigger if exists guard_wallet_table_bank_ref on public.slip_verifications;
create trigger guard_wallet_table_bank_ref before insert or update of transaction_ref on public.slip_verifications
for each row execute function shop_finance_private.guard_wallet_table_bank_ref();

create or replace function shop_finance_private.reserve_table_payment_ref(p_shop text,p_entry uuid,p_ref text)
returns void language plpgsql set search_path = '' as $$
begin
  if p_ref is null or char_length(btrim(p_ref)) not between 1 and 160 then raise exception 'TABLE_PAYMENT_REFERENCE_REQUIRED'; end if;
  perform pg_advisory_xact_lock(hashtextextended('table-wallet-slip:' || btrim(p_ref),0));
  if exists (select 1 from public.slip_verifications where transaction_ref=btrim(p_ref))
    or exists (select 1 from public.wallet_slip_credits where transaction_ref=btrim(p_ref)) then
    raise exception 'TABLE_PAYMENT_DUPLICATE';
  end if;
  insert into shop_finance_private.table_payment_bank_refs values (btrim(p_ref),p_shop,p_entry);
exception when unique_violation then raise exception 'TABLE_PAYMENT_DUPLICATE';
end;
$$;

create or replace function shop_finance_private.guard_wallet_table_image()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('table-wallet-slip:' || btrim(new.transaction_ref),0));
  perform pg_advisory_xact_lock(hashtextextended('table-wallet-image:' || new.image_hash,0));
  if exists (select 1 from shop_finance_private.table_payment_entries e
    where e.image_hash=new.image_hash and e.status='posted') then
    raise unique_violation using message='Slip image already recorded for a table payment';
  end if;
  return new;
end;
$$;
drop trigger if exists guard_wallet_table_image on public.wallet_slip_credits;
create trigger guard_wallet_table_image before insert on public.wallet_slip_credits
for each row execute function shop_finance_private.guard_wallet_table_image();

revoke execute on function shop_finance_private.reserve_table_payment_ref(text,uuid,text) from public,anon,authenticated;

create or replace function public.staff_table_payment(p_shop text,p_actor text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  staff public.users%rowtype;
  entry shop_finance_private.table_payment_entries%rowtype;
  bill record;
  result jsonb;
  entry_id uuid;
  staff_key text;
  ref text;
  requested_round text := p_data->>'round_id';
  asked_table text := p_data->>'table_no';
  method text := p_data->>'method';
  direction text := p_data->>'direction';
  image text := p_data->>'image_path';
  allocation jsonb := p_data->'allocations';
  total numeric;
  net numeric;
  counted numeric;
  expected uuid[];
  supplied uuid[];
begin
  select u.* into staff from public.users u join public.shops s using(shop_id)
  where u.shop_id=p_shop and u.uid=p_actor and u.status='Active' and lower(s.status)='active'
    and u.role in ('Admin','Superadmin','Cashier','Operator');
  if not found then raise exception 'ADMIN_REQUIRED'; end if;
  if p_action='setup' then return jsonb_build_object('code','READY'); end if;
  if p_action <> 'submit' and staff.role='Operator' then raise exception 'ADMIN_REQUIRED'; end if;

  if p_action='report' then
    return jsonb_build_object('rounds',coalesce((
      select jsonb_agg(to_jsonb(x)) from (
        select round_id,status from public.rounds where shop_id=p_shop and status='Ended'
        order by created_at desc,round_id desc limit 50
      ) x
    ),'[]'::jsonb),'entries',coalesce((
      select jsonb_agg(to_jsonb(e) order by e.created_at,e.id)
      from shop_finance_private.table_payment_entries e
      where e.shop_id=p_shop and (e.round_id=requested_round or e.status='pending'
        or (e.status='posted' and e.method='advance' and e.reimbursed_at is null))
    ),'[]'::jsonb));
  end if;

  if p_action='clear' then
    staff_key := p_data->>'staff_uid';
    if staff_key is null or requested_round is null then raise exception 'TABLE_PAYMENT_INVALID'; end if;
    perform pg_advisory_xact_lock(hashtextextended(p_shop||':'||requested_round||':'||staff_key,0));
    if exists(select 1 from shop_finance_private.table_payment_entries e where e.shop_id=p_shop
      and e.round_id=requested_round and e.actor_uid=staff_key and e.status='pending') then
      raise exception 'TABLE_PAYMENT_REVIEW_PENDING';
    end if;
    select array_agg(e.id order by e.id), coalesce(sum(case when e.method='cash'
      then case when e.direction='deposit' then e.amount else -e.amount end else 0 end),0)
      into expected,net from shop_finance_private.table_payment_entries e
      where e.shop_id=p_shop and e.round_id=requested_round and e.actor_uid=staff_key
        and e.status='posted' and e.cleared_at is null;
    select array_agg(value::uuid order by value::uuid) into supplied from jsonb_array_elements_text(p_data->'entry_ids');
    counted := (p_data->>'counted_cash')::numeric;
    if supplied is null or supplied is distinct from expected or counted is null then
      raise exception 'TABLE_PAYMENT_RECONCILE_MISMATCH';
    end if;
    insert into shop_finance_private.table_payment_cash_counts
      (shop_id,round_id,staff_uid,cashier_uid,entry_ids,expected_cash,counted_cash)
      values(p_shop,requested_round,staff_key,p_actor,expected,net,counted);
    if counted <> net then return jsonb_build_object('code','MISMATCH','difference',counted-net); end if;
    update shop_finance_private.table_payment_entries e set cleared_at=now(),cleared_by=p_actor
    where e.shop_id=p_shop and e.id=any(expected);
    return jsonb_build_object('code','CLEARED','cash_net',net);
  end if;

  entry_id := (p_data->>'id')::uuid;
  if entry_id is null then raise exception 'TABLE_PAYMENT_INVALID'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_shop||':payment:'||entry_id,0));
  select * into entry from shop_finance_private.table_payment_entries where shop_id=p_shop and id=entry_id for update;

  if p_action='submit' and not found then
    if jsonb_typeof(allocation) is distinct from 'array' or jsonb_array_length(allocation) not between 1 and 36
      or direction is null or direction not in ('deposit','withdraw') or method is null or method not in ('cash','transfer','advance')
      or (method='advance' and direction<>'withdraw') or (method<>'cash' and image is null)
      or not exists(select 1 from public.rounds where shop_id=p_shop and round_id=requested_round and status='Ended')
      or not exists(select 1 from public.tables where shop_id=p_shop and table_no=asked_table and parent_table_no is null)
    then raise exception 'TABLE_PAYMENT_INVALID'; end if;

    if exists(select 1 from jsonb_to_recordset(allocation) a(table_no text,amount numeric)
      left join public.tables d on d.shop_id=p_shop and d.table_no=a.table_no
      where d.id is null or d.cash_limit is null or d.guest_bill_closed
       or not coalesce((d.parent_table_no is null and d.table_no=asked_table) or d.parent_table_no=asked_table,false)
       or a.amount is null or a.amount not between 0.01 and 999999999 or a.amount<>round(a.amount,2))
      or (select count(distinct x->>'table_no') from jsonb_array_elements(allocation) x)<>jsonb_array_length(allocation)
    then raise exception 'TABLE_PAYMENT_INVALID'; end if;

    select sum(a.amount) into total from jsonb_to_recordset(allocation) a(amount numeric);
    perform pg_advisory_xact_lock(hashtextextended(p_shop||':'||requested_round||':'||p_actor,0));
    insert into shop_finance_private.table_payment_entries
      (shop_id,id,physical_table,round_id,actor_uid,actor_name,direction,method,allocations,amount,image_path,image_hash,review_code)
    values (p_shop,entry_id,asked_table,requested_round,p_actor,coalesce(nullif(staff.display_name,''),staff.member_id,p_actor),
      direction,method,allocation,total,image,p_data->>'image_hash',p_data->>'review_code') returning * into entry;
  elsif not found then raise exception 'TABLE_PAYMENT_NOT_FOUND';
  elsif p_action='submit' then
    if entry.actor_uid<>p_actor or entry.allocations<>allocation or entry.round_id<>requested_round
      or entry.physical_table<>asked_table or entry.direction<>direction or entry.method<>method
    then raise exception 'TABLE_PAYMENT_INVALID'; end if;
    return jsonb_build_object('code',upper(entry.status));
  end if;

  if p_action='reimburse' then
    if entry.status<>'posted' or entry.method<>'advance' or image is null or (p_data->>'image_hash')=entry.image_hash then raise exception 'TABLE_PAYMENT_INVALID'; end if;
    if entry.reimbursed_at is not null then return jsonb_build_object('code','REIMBURSED'); end if;
    ref := btrim(p_data->>'bank_ref');
    perform shop_finance_private.reserve_table_payment_ref(p_shop,entry_id,ref);
    update shop_finance_private.table_payment_entries e set reimbursed_at=now(),reimbursed_by=p_actor,
      reimbursement_path=image,reimbursement_ref=ref where e.shop_id=p_shop and e.id=entry_id;
    return jsonb_build_object('code','REIMBURSED');
  end if;
  if entry.status<>'pending' then return jsonb_build_object('code',upper(entry.status)); end if;
  perform pg_advisory_xact_lock(hashtextextended(p_shop||':'||entry.round_id||':'||entry.actor_uid,0));
  if p_action='reject' then
    update shop_finance_private.table_payment_entries e set status='rejected',reviewed_by=p_actor,reviewed_at=now()
    where e.shop_id=p_shop and e.id=entry_id;
    return jsonb_build_object('code','REJECTED');
  end if;
  if p_action not in ('submit','approve') then raise exception 'TABLE_PAYMENT_INVALID'; end if;
  ref := btrim(p_data->>'bank_ref');
  if p_action='submit' and entry.method<>'cash' and ref is null then return jsonb_build_object('code','PENDING'); end if;

  begin
    if entry.method<>'cash' then
      perform shop_finance_private.reserve_table_payment_ref(p_shop,entry_id,ref);
      if entry.image_hash is not null then
        perform pg_advisory_xact_lock(hashtextextended('table-wallet-image:' || entry.image_hash,0));
        if exists (select 1 from public.wallet_slip_credits where image_hash=entry.image_hash) then
          raise exception 'TABLE_PAYMENT_DUPLICATE';
        end if;
      end if;
    end if;
    -- Lock in a consistent order. The existing payment routine validates current balances and round status.
    for bill in select * from jsonb_to_recordset(entry.allocations) as a(table_no text,amount numeric) order by a.table_no loop
      result := public.record_cash_table_payment(p_shop,bill.table_no,md5(p_shop||':'||entry_id::text||':'||bill.table_no)::uuid,
        entry.direction,bill.amount,entry.actor_name);
      if result->>'code' is distinct from 'RECORDED' then raise exception '%',coalesce(result->>'code','TABLE_PAYMENT_UNAVAILABLE'); end if;
    end loop;
    update shop_finance_private.table_payment_entries e set status='posted',bank_ref=ref,
      reviewed_by=case when p_action='approve' or entry.method='cash' then p_actor end,reviewed_at=now()
    where e.shop_id=p_shop and e.id=entry_id;
  exception
    when unique_violation then
      if p_action='submit' and entry.method<>'cash' then
        update shop_finance_private.table_payment_entries e set review_code='TABLE_PAYMENT_DUPLICATE' where e.shop_id=p_shop and e.id=entry_id;
        return jsonb_build_object('code','PENDING');
      end if;
      raise exception 'TABLE_PAYMENT_DUPLICATE';
    when raise_exception then
      if p_action='submit' and entry.method<>'cash' then
        update shop_finance_private.table_payment_entries e set review_code=sqlerrm where e.shop_id=p_shop and e.id=entry_id;
        return jsonb_build_object('code','PENDING');
      end if;
      raise;
  end;
  return jsonb_build_object('code','POSTED');
end;
$$;

revoke execute on function public.staff_table_payment(text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.staff_table_payment(text,text,text,jsonb) to service_role;
commit;
