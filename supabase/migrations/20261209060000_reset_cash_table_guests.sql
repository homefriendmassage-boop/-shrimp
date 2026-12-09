begin;

create or replace function public.manage_cash_table_guests(
  p_shop text, p_actor text, p_table text, p_action text, p_bill text, p_name text, p_guest text, p_expected uuid
) returns jsonb language plpgsql set search_path = '' as $$
declare
  desk public.tables%rowtype;
  bill public.tables%rowtype;
  incoming shop_finance_private.table_guest_scans%rowtype;
  next_no text;
  day_now date := public.shop_accounting_day(clock_timestamp());
begin
  if not exists (select from public.users u join public.shops s using(shop_id)
    where u.shop_id=p_shop and u.uid=p_actor and u.status='Active'
    and (u.role in ('Admin','Superadmin','Cashier') or (u.role='Operator' and p_action='list')) and lower(s.status)='active')
  then return jsonb_build_object('code','ADMIN_REQUIRED'); end if;
  select * into desk from public.tables where shop_id=p_shop and table_no=p_table
    and parent_table_no is null for update;
  if not found or desk.cash_limit is null or desk.is_hidden then return jsonb_build_object('code','CASH_TABLE_REQUIRED'); end if;

  if p_action='list' then
    return jsonb_build_object('code','OK','generation',desk.qr_generation,'scans',coalesce((
      select jsonb_agg(jsonb_build_object('uid',s.uid,'name',s.display_name,'picture',s.picture) order by s.display_name,s.uid)
      from shop_finance_private.table_guest_scans s
      where s.shop_id=p_shop and s.table_no=p_table and s.day=day_now and s.generation is not distinct from desk.qr_generation
      and not exists (select from public.tables b where b.shop_id=p_shop and b.parent_table_no=p_table
        and not b.guest_bill_closed and b.guest_uid=s.uid)
    ),'[]'::jsonb));
  end if;
  if desk.qr_generation is distinct from p_expected then return jsonb_build_object('code','TABLE_QR_INVALID'); end if;
  if p_action='rotate' then
    -- Lock the bills before checking credit and bets. Payments and corrections
    -- can lock a child directly, without taking the physical table lock.
    perform 1 from public.tables where shop_id=p_shop and parent_table_no=p_table
      and not guest_bill_closed order by table_no for update;
    if coalesce(desk.credit,0)<>0 or exists (
      select from public.tables b
      where b.shop_id=p_shop and b.parent_table_no=p_table and not b.guest_bill_closed
        and coalesce(b.credit,0)<>0
    ) or exists (
      select from public.bets b
      join public.tables t on t.shop_id=b.shop_id and t.table_no=b.table_no
      where b.shop_id=p_shop and b.cash_table and b.status='Active'
        and (t.id=desk.id or (t.parent_table_no=p_table and not t.guest_bill_closed))
    ) then return jsonb_build_object('code','GUEST_BILLS_UNSETTLED'); end if;
    update public.tables set guest_bill_closed=true,is_open=false,is_hidden=true,
      guest_scan_day=day_now,qr_generation=desk.qr_generation
    where shop_id=p_shop and parent_table_no=p_table and not guest_bill_closed;
    delete from shop_finance_private.table_guest_scans where shop_id=p_shop and table_no=p_table;
    update public.tables set qr_generation=gen_random_uuid() where id=desk.id;
    return jsonb_build_object('code','OK');
  end if;

  if p_action in ('edit','close') then
    select * into bill from public.tables where shop_id=p_shop and parent_table_no=p_table
      and table_no=p_bill and not guest_bill_closed for update;
    if not found then return jsonb_build_object('code','GUEST_BILL_NOT_FOUND'); end if;
  end if;
  if p_action='close' then
    if coalesce(bill.credit,0)<>0 or exists (select from public.bets where shop_id=p_shop
      and table_no=p_bill and cash_table and status='Active')
    then return jsonb_build_object('code','GUEST_BILLS_UNSETTLED'); end if;
    update public.tables set guest_bill_closed=true,is_open=false,is_hidden=true,
      guest_scan_day=day_now,qr_generation=desk.qr_generation where id=bill.id;
    delete from shop_finance_private.table_guest_scans where shop_id=p_shop and table_no=p_table and uid=bill.guest_uid;
    return jsonb_build_object('code','OK');
  end if;
  if p_action not in ('add','edit') or p_name is null or char_length(btrim(p_name)) not between 1 and 40
    then return jsonb_build_object('code','GUEST_NAME_INVALID'); end if;
  if exists (select from public.tables where shop_id=p_shop and parent_table_no=p_table
    and not guest_bill_closed and id is distinct from bill.id
    and lower(table_name)=lower(btrim(p_name))) then return jsonb_build_object('code','GUEST_NAME_DUPLICATE'); end if;
  if p_action='add' and (coalesce(desk.credit,0)<>0 or exists (
    select from public.bets where shop_id=p_shop and table_no=p_table and cash_table and status='Active'))
  then return jsonb_build_object('code','GUEST_BILLS_UNSETTLED'); end if;
  if p_guest is not null and p_guest is distinct from bill.guest_uid then
    select * into incoming from shop_finance_private.table_guest_scans
      where shop_id=p_shop and table_no=p_table and day=day_now and uid=p_guest
      and generation is not distinct from desk.qr_generation;
    if not found or exists (select from public.tables where shop_id=p_shop and parent_table_no=p_table
      and not guest_bill_closed and guest_uid=p_guest) then return jsonb_build_object('code','GUEST_SCAN_NOT_FOUND'); end if;
    if bill.guest_uid is not null then return jsonb_build_object('code','GUEST_ALREADY_LINKED'); end if;
  end if;
  if p_action='edit' then
    update public.tables set table_name=btrim(p_name), guest_uid=coalesce(p_guest,guest_uid) where id=bill.id;
    return jsonb_build_object('code','OK','bill',p_bill);
  end if;
  loop
    next_no := nextval('shop_finance_private.guest_bill_number')::text;
    exit when not exists (select from public.tables where shop_id=p_shop and table_no=next_no);
  end loop;
  insert into public.tables(shop_id,table_no,table_name,parent_table_no,guest_uid,credit,cash_limit,is_open,is_hidden)
  values(p_shop,next_no,btrim(p_name),p_table,p_guest,0,desk.cash_limit,true,false);
  return jsonb_build_object('code','OK','bill',next_no);
end;
$$;

-- QR signatures already expire at 06:00 Bangkok time. Close old settled
-- guest bills without rotating the newly issued QR for the current day.
create function shop_finance_private.close_expired_cash_table_guests(p_now timestamptz)
returns integer language plpgsql set search_path = '' as $$
declare
  day_now date := public.shop_accounting_day(p_now);
  cutoff timestamptz := (day_now + time '06:00') at time zone 'Asia/Bangkok';
  locked_bills public.tables[];
  closed_count integer;
begin
  select array(
    select t from public.tables t
    where t.parent_table_no is not null and not t.guest_bill_closed
      and coalesce(t.created_at, '-infinity'::timestamptz) < cutoff
      and coalesce(t.credit,0)=0
    order by t.shop_id,t.table_no
    for update skip locked
  ) into locked_bills;

  update public.tables t set guest_bill_closed=true,is_open=false,is_hidden=true,
    guest_scan_day=day_now-1
  from unnest(locked_bills) locked
  where t.id=locked.id
    and not exists (
      select from public.bets b where b.shop_id=t.shop_id and b.table_no=t.table_no
        and b.cash_table and b.status='Active'
    );
  get diagnostics closed_count = row_count;

  delete from shop_finance_private.table_guest_scans where day < day_now;
  return closed_count;
end;
$$;

revoke all on function shop_finance_private.close_expired_cash_table_guests(timestamptz)
  from public,anon,authenticated,service_role;

-- The job starts each new Bangkok accounting day at 06:00 and retries
-- skipped or unsettled bills every five minutes.
select cron.schedule(
  'close-expired-cash-table-guests', '*/5 * * * *',
  'select shop_finance_private.close_expired_cash_table_guests(clock_timestamp())'
);

commit;
