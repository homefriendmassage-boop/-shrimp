begin;

alter table public.platform_billing_orders
  add column upgrade_from text references public.platform_billing_products(sku),
  add column upgrade_period_start timestamptz,
  add column upgrade_ends_at timestamptz,
  add column superseded_at timestamptz,
  add check (
    (upgrade_from is null and upgrade_period_start is null and upgrade_ends_at is null)
    or (upgrade_from is not null and upgrade_period_start is not null and upgrade_ends_at is not null
        and upgrade_from<>sku and slip_credits=0)
  );

drop index public.platform_billing_pending_sku;
create unique index platform_billing_pending_sku on public.platform_billing_orders(shop_id,sku)
  where paid_at is null and superseded_at is null;

create or replace function public.read_shop_plan_features(p_shop text,p_at timestamptz default statement_timestamp())
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object(
    'tables', levels.tier>=2,
    'promoters', levels.tier>=3,
    'plan_code', coalesce(period.plan_code,s.plan_code),
    'paid_until',s.paid_until,
    'period_end',case when period.starts_at is not null then least(s.paid_until,upcoming.starts_at) end,
    'monthly_remaining',case when s.paid_until>p_at then coalesce(period.remaining_slips,0) else 0 end,
    'next_plan', upcoming.plan_code,'next_start',upcoming.starts_at
  )
  from (select p_shop as shop_id) shop
  left join public.platform_billing_state s using(shop_id)
  left join public.platform_shop_plan_requests r using(shop_id)
  left join lateral (
    select p.* from public.platform_billing_periods p
    where p.shop_id=p_shop and p.starts_at<=p_at order by p.starts_at desc limit 1
  ) period on true
  left join lateral (
    select p.plan_code,p.starts_at from public.platform_billing_periods p
    where p.shop_id=p_shop and p.starts_at>p_at order by p.starts_at limit 1
  ) upcoming on true
  cross join lateral (
    select case
      when p_shop='SHOP_000' or (r.shop_id is null and s.plan_code is null) then 3
      when s.paid_until>p_at and period.grandfathered then 3
      when s.paid_until>p_at then case coalesce(period.plan_code,s.plan_code)
        when 'pro' then 3 when 'basic' then 2 else 1 end
      when s.plan_code is null and r.plan_code='free' and r.trial_ends_at>p_at then 3
      else 0 end as tier
  ) levels
$$;

create function public.platform_plan_upgrade_quotes(p_shop text,p_at timestamptz default statement_timestamp())
returns table (sku text,amount integer,from_plan text,period_start timestamptz,ends_at timestamptz)
language sql stable set search_path='' as $$
  select target.sku,target.amount-current.amount,current.sku,period.starts_at,
    (public.read_shop_plan_features(p_shop,p_at)->>'period_end')::timestamptz
  from public.platform_billing_state s
  cross join lateral (
    select p.starts_at,p.plan_code from public.platform_billing_periods p
    where p.shop_id=s.shop_id and p.starts_at<=p_at order by p.starts_at desc limit 1
  ) period
  join public.platform_billing_products current on current.sku=period.plan_code and current.kind='plan'
  join public.platform_billing_products target on target.kind='plan' and target.amount>current.amount
    and array_position(array['starter','basic','pro'],target.sku)>
        array_position(array['starter','basic','pro'],current.sku)
  where s.shop_id=p_shop and s.paid_until>p_at
$$;
revoke all on function public.platform_plan_upgrade_quotes(text,timestamptz) from public,anon,authenticated;
grant execute on function public.platform_plan_upgrade_quotes(text,timestamptz) to service_role;

create or replace function public.create_platform_billing_order(p_shop text,p_sku text)
returns public.platform_billing_orders language plpgsql set search_path='' as $$
declare
  product public.platform_billing_products%rowtype;
  pending public.platform_billing_orders%rowtype;
  quote record;
  quoted_at timestamptz;
  amount_due integer;
begin
  perform 1 from public.shops where shop_id=p_shop for update;
  if not found then return null; end if;
  select * into product from public.platform_billing_products where sku=p_sku;
  if not found then return null; end if;
  quoted_at := clock_timestamp();
  select * into quote from public.platform_plan_upgrade_quotes(p_shop,quoted_at) q where q.sku=p_sku;
  amount_due := coalesce(quote.amount,product.amount);
  select * into pending from public.platform_billing_orders o
    where o.shop_id=p_shop and o.sku=p_sku and o.paid_at is null and o.superseded_at is null for update;
  if found then
    if pending.amount=amount_due and pending.slip_credits=product.slip_credits
      and pending.upgrade_from is not distinct from quote.from_plan
      and pending.upgrade_period_start is not distinct from quote.period_start
      and pending.upgrade_ends_at is not distinct from quote.ends_at then
      return pending;
    end if;
    update public.platform_billing_orders set superseded_at=quoted_at where id=pending.id;
  end if;
  insert into public.platform_billing_orders(shop_id,sku,amount,slip_credits,upgrade_from,upgrade_period_start,upgrade_ends_at)
    values(p_shop,p_sku,amount_due,product.slip_credits,quote.from_plan,quote.period_start,quote.ends_at)
    returning * into pending;
  return pending;
end $$;

create function public.platform_billing_order_payable(p_shop text,p_order uuid,p_at timestamptz default statement_timestamp())
returns boolean language sql stable set search_path='' as $$
  select exists (
    select 1 from public.platform_billing_orders o
    where o.shop_id=p_shop and o.id=p_order and (
      o.paid_at is not null or (o.superseded_at is null and (
        (o.upgrade_from is null and not exists (
          select 1 from public.platform_plan_upgrade_quotes(p_shop,p_at) q where q.sku=o.sku
        )) or exists (
          select 1 from public.platform_plan_upgrade_quotes(p_shop,p_at) q
          where q.sku=o.sku and q.from_plan=o.upgrade_from
            and q.period_start=o.upgrade_period_start and q.ends_at=o.upgrade_ends_at
        )
      ))
    )
  )
$$;
revoke all on function public.platform_billing_order_payable(text,uuid,timestamptz) from public,anon,authenticated;
grant execute on function public.platform_billing_order_payable(text,uuid,timestamptz) to service_role;

create or replace function public.settle_platform_billing_order(
  p_shop text, p_order uuid, p_ref text, p_amount numeric,
  p_bank text, p_account text, p_transfer_at timestamptz
)
returns text
language plpgsql set search_path = ''
as $$
declare
  bill public.platform_billing_orders%rowtype;
  entitlement public.platform_billing_state%rowtype;
  requested_plan text;
  current_plan text;
  starts timestamptz;
  ends timestamptz;
  paid_at_now timestamptz;
  included integer;
  prior_included integer;
  levels text[] := array['starter','basic','pro'];
begin
  perform 1 from public.shops where shop_id = p_shop for update;
  if not found then return 'SHOP_INVALID'; end if;
  select * into bill from public.platform_billing_orders where shop_id = p_shop and id = p_order for update;
  if not found then return 'ORDER_INVALID'; end if;
  if bill.paid_at is not null then return 'ALREADY_PAID'; end if;
  if p_ref is null or length(p_ref) not between 1 and 160 or p_amount is distinct from bill.amount::numeric
      or p_transfer_at is null or p_transfer_at < bill.created_at - interval '2 minutes'
      or p_transfer_at > now() + interval '1 minute' then return 'SLIP_INVALID'; end if;
  if not exists (select 1 from public.platform_billing_receiver
      where enabled and verified_bank_code = p_bank and verified_bank_number = p_account)
      or exists (select 1 from public.wallet_receiving_accounts
      where bank_code = p_bank and bank_number = p_account and enabled) then return 'RECEIVER_MISMATCH'; end if;
  if exists (select 1 from public.slip_verifications where transaction_ref = p_ref)
      or exists (select 1 from public.platform_billing_orders where transaction_ref = p_ref) then return 'DUPLICATE_SLIP'; end if;

  insert into public.platform_billing_state (shop_id) values (p_shop) on conflict (shop_id) do nothing;
  select * into strict entitlement from public.platform_billing_state where shop_id = p_shop for update;

  paid_at_now := clock_timestamp();
  if not public.platform_billing_order_payable(p_shop,bill.id,paid_at_now) then return 'ORDER_QUOTE_EXPIRED'; end if;
  if bill.upgrade_from is not null then
    select monthly_slips into strict prior_included from public.platform_billing_products where sku=bill.upgrade_from;
    select monthly_slips into strict included from public.platform_billing_products where sku=bill.sku;
    update public.platform_billing_periods
      set plan_code=bill.sku,remaining_slips=remaining_slips+greatest(included-prior_included,0),grandfathered=false
      where shop_id=p_shop and starts_at=bill.upgrade_period_start;
    update public.platform_billing_state set plan_code=bill.sku where shop_id=p_shop;
  elsif bill.slip_credits > 0 then
    update public.platform_billing_state set slip_balance = slip_balance + bill.slip_credits where shop_id = p_shop;
  else
    current_plan := public.read_shop_plan_features(p_shop,paid_at_now)->>'plan_code';
    starts := paid_at_now;
    if entitlement.paid_until>paid_at_now then
      if array_position(levels,bill.sku)<=array_position(levels,current_plan)
        or exists(select 1 from public.platform_billing_periods where shop_id=p_shop and starts_at>paid_at_now) then
        starts := entitlement.paid_until;
      else
        update public.platform_billing_periods set ends_at=paid_at_now
          where shop_id=p_shop and starts_at<paid_at_now and ends_at>paid_at_now;
      end if;
    end if;
    ends := ((starts at time zone 'Asia/Bangkok') + interval '1 month') at time zone 'Asia/Bangkok';
    select monthly_slips into strict included from public.platform_billing_products where sku=bill.sku;
    insert into public.platform_billing_periods(shop_id,starts_at,ends_at,plan_code,remaining_slips)
      values(p_shop,starts,ends,bill.sku,included);
    update public.platform_billing_state set plan_code=case when starts=paid_at_now then bill.sku else plan_code end,
      paid_until=ends where shop_id=p_shop;
    select plan_code into requested_plan from public.platform_shop_plan_requests where shop_id = p_shop;
    if entitlement.plan_code is null and requested_plan in ('starter', 'basic', 'pro') then
      update public.shops set status = 'active' where shop_id = p_shop and lower(status) = 'inactive';
    end if;
  end if;
  update public.platform_billing_orders set paid_at=paid_at_now,transaction_ref=p_ref where id=bill.id;
  return 'PAID';
exception when unique_violation then
  if exists (select 1 from public.platform_billing_orders where transaction_ref = p_ref) then return 'DUPLICATE_SLIP'; end if;
  raise;
end;
$$;

commit;
