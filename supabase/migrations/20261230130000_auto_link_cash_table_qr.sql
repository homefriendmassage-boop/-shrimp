begin;

create or replace function public.cash_table_guest_scan(
  p_shop text, p_table text, p_day date, p_generation uuid, p_uid text, p_name text, p_picture text
) returns jsonb language plpgsql set search_path = '' as $$
declare
  desk public.tables%rowtype;
  bill_no text;
  has_bills boolean;
  released boolean;
  clean_parent boolean;
begin
  if p_name is null then
    select * into desk from public.tables where shop_id = p_shop and table_no = p_table
      and parent_table_no is null for share;
  else
    -- Registration serializes with staff assignment, closure and QR rotation.
    select * into desk from public.tables where shop_id = p_shop and table_no = p_table
      and parent_table_no is null for update;
  end if;
  if not found or desk.qr_generation is distinct from p_generation
    or p_day is distinct from public.shop_accounting_day(clock_timestamp()) then
    return jsonb_build_object('code','TABLE_QR_INVALID');
  end if;
  if not desk.is_open or desk.is_hidden or desk.cash_limit is null then
    return jsonb_build_object('code','TABLE_CLOSED');
  end if;
  -- A released customer must be assigned to another bill by staff, even on the same QR.
  select exists (select from public.tables where shop_id=p_shop and parent_table_no=p_table
    and guest_uid=p_uid and guest_bill_closed and guest_scan_day=p_day
    and qr_generation is not distinct from desk.qr_generation) into released;
  if p_name is not null then
  insert into shop_finance_private.table_guest_scans(shop_id,table_no,day,uid,generation,display_name,picture)
  values(p_shop,p_table,p_day,p_uid,p_generation,left(coalesce(nullif(p_name,''),'สมาชิก LINE'),120),p_picture)
  on conflict (shop_id,table_no,day,uid) do nothing;
  end if;
  select table_no into bill_no from public.tables where shop_id=p_shop and parent_table_no=p_table
    and guest_uid=p_uid and not guest_bill_closed;
  if bill_no is not null then return jsonb_build_object('code','OK','bill',bill_no); end if;

  select exists (select from public.tables where shop_id=p_shop and parent_table_no=p_table
    and not guest_bill_closed) into has_bills;
  if p_name is not null and not released then
    clean_parent := coalesce(desk.credit,0) = 0 and not exists (
      select 1 from public.bets where shop_id=p_shop and table_no=p_table
        and cash_table and status='Active');
    if clean_parent and exists (
      select 1 from public.users u
      join public.shops s on s.shop_id=u.shop_id
      join public.membership_applications a on a.shop_id=u.shop_id and a.line_uid=u.uid and a.member_id=u.member_id
      where u.shop_id=p_shop and u.uid=p_uid and u.status='Active'
        and u.role not in ('MC','Cashier','Operator')
        and a.state='Approved' and lower(s.status)='active'
    ) then
      loop
        bill_no := nextval('shop_finance_private.guest_bill_number')::text;
        exit when not exists (select from public.tables where shop_id=p_shop and table_no=bill_no);
      end loop;
      insert into public.tables(shop_id,table_no,table_name,parent_table_no,guest_uid,credit,cash_limit,is_open,is_hidden)
      values(p_shop,bill_no,left(coalesce(nullif(btrim(p_name),''),'สมาชิก LINE'),40),p_table,p_uid,0,desk.cash_limit,true,false);
      return jsonb_build_object('code','OK','bill',bill_no);
    end if;
  end if;
  return jsonb_build_object('code','OK','bill',case when not has_bills and not released then p_table end);
end;
$$;

commit;
