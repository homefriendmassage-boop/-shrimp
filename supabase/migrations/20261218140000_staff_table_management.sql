begin;

alter table public.tables add column if not exists archived_at timestamptz;
do $$ begin
  if not exists (select 1 from pg_constraint where conrelid = 'public.tables'::regclass and conname = 'archived_table_closed') then
    alter table public.tables add constraint archived_table_closed
      check (archived_at is null or (is_hidden and not is_open and coalesce(credit, 0) = 0));
  end if;
end $$;

-- A rescan or QR change can clear the scan queue, so retain the last accounting day of a scan.
create table if not exists shop_finance_private.table_scan_activity (
  shop_id text not null,
  table_no text not null,
  last_day date not null,
  primary key (shop_id, table_no)
);
alter table shop_finance_private.table_scan_activity enable row level security;

create or replace function shop_finance_private.remember_table_scan()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into shop_finance_private.table_scan_activity as activity(shop_id, table_no, last_day)
    values (new.shop_id, new.table_no, new.day)
    on conflict (shop_id, table_no) do update set last_day = excluded.last_day
      where activity.last_day < excluded.last_day;
  return new;
end;
$$;
drop trigger if exists remember_table_scan on shop_finance_private.table_guest_scans;
create trigger remember_table_scan after insert or update on shop_finance_private.table_guest_scans
for each row execute function shop_finance_private.remember_table_scan();

insert into shop_finance_private.table_scan_activity as activity(shop_id, table_no, last_day)
select shop_id, table_no, max(day) from shop_finance_private.table_guest_scans group by shop_id, table_no
on conflict (shop_id, table_no) do update set last_day = excluded.last_day where activity.last_day < excluded.last_day;

create or replace function public.manage_staff_table(
  p_shop text, p_actor text, p_table text, p_operation text, p_name text, p_limit numeric
) returns text language plpgsql set search_path = '' as $$
declare
  desk public.tables%rowtype;
  desks text[];
  today date;
  day_start timestamptz;
begin
  if not exists (
    select 1 from public.users u join public.shops s using (shop_id)
    where u.shop_id = p_shop and u.uid = p_actor and u.status = 'Active'
      and u.role in ('Admin','Superadmin','MC') and lower(s.status) = 'active'
  ) then return 'ADMIN_REQUIRED'; end if;
  if p_table is null or p_table !~ '^[0-9]{1,8}$' or p_operation is null
    or p_operation not in ('add','rename','remove')
    or char_length(btrim(p_name)) > 40
    or (p_limit is not null and (p_limit not between 0.01 and 999999999 or p_limit <> round(p_limit, 2)))
  then return 'TABLE_INVALID'; end if;

  if p_operation = 'add' then
    begin
      insert into public.tables(shop_id, table_no, table_name, credit, cash_limit)
      values (p_shop, p_table, nullif(btrim(p_name), ''), 0, p_limit);
    exception when unique_violation then return 'TABLE_ALREADY_EXISTS';
    end;
    return 'OK';
  end if;

  select * into desk from public.tables
  where shop_id = p_shop and table_no = p_table and parent_table_no is null for update;
  if not found then return 'TABLE_NOT_FOUND'; end if;
  if desk.archived_at is not null then
    return case when p_operation = 'remove' then 'OK' else 'TABLE_NOT_FOUND' end;
  end if;
  if p_operation = 'rename' then
    update public.tables set table_name = nullif(btrim(p_name), '') where id = desk.id;
    return 'OK';
  end if;

  -- The root lock serializes QR scans and creation of new guest bills.
  perform 1 from public.tables
    where shop_id = p_shop and parent_table_no = p_table order by table_no for update;
  select array_prepend(p_table, array(select table_no from public.tables
    where shop_id = p_shop and parent_table_no = p_table)) into desks;
  today := public.shop_accounting_day(clock_timestamp());
  day_start := (today + time '06:00') at time zone 'Asia/Bangkok';

  if exists (select 1 from public.bets b where b.shop_id = p_shop and b.table_no = any(desks)
        and (b.created_at >= day_start or exists (
          select 1 from public.rounds r where r.shop_id = b.shop_id and r.round_id = b.round_id
            and (r.created_at >= day_start or r.settled_at >= day_start))))
    or exists (select 1 from public.transactions t where t.shop_id = p_shop and t.created_at >= day_start
        and (t.cash_table_no = any(desks) or
          (t.target_type = 'table' and t.target_id = any(array(select 'โต๊ะ ' || x from unnest(desks) x)))))
    or exists (select 1 from public.cash_table_bet_corrections c where c.shop_id = p_shop
        and c.table_no = any(desks) and c.created_at >= day_start)
    or exists (select 1 from public.tables where shop_id = p_shop and parent_table_no = p_table
        and (created_at >= day_start or guest_scan_day >= today))
    or exists (select 1 from shop_finance_private.table_guest_scans s where s.shop_id = p_shop
        and s.table_no = p_table and s.day >= today)
    or exists (select 1 from shop_finance_private.table_scan_activity s where s.shop_id = p_shop
        and s.table_no = p_table and s.last_day >= today)
  then return 'TABLE_USED_TODAY'; end if;

  if exists (select 1 from public.tables where shop_id = p_shop and table_no = any(desks) and coalesce(credit, 0) <> 0)
    or exists (select 1 from public.bets where shop_id = p_shop and table_no = any(desks) and status = 'Active')
  then return 'TABLE_HAS_PENDING'; end if;

  update public.tables set archived_at = clock_timestamp(), is_hidden = true, is_open = false,
    guest_bill_closed = (parent_table_no is not null), qr_generation = gen_random_uuid()
    where shop_id = p_shop and table_no = any(desks);
  return 'OK';
end;
$$;

revoke execute on function public.manage_staff_table(text,text,text,text,text,numeric) from public, anon, authenticated;
grant execute on function public.manage_staff_table(text,text,text,text,text,numeric) to service_role;

commit;
