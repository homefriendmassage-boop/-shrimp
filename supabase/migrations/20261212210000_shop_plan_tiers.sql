begin;

alter table public.platform_billing_products
  add column monthly_slips integer not null default 0 check (monthly_slips>=0);
update public.platform_billing_products set monthly_slips=case sku
  when 'starter' then 100 when 'basic' then 300 when 'pro' then 500 end
where sku in ('starter','basic','pro');

create table public.platform_billing_periods (
  shop_id text not null references public.shops(shop_id) on delete cascade,
  starts_at timestamptz not null,
  ends_at timestamptz not null check (ends_at>starts_at),
  plan_code text not null references public.platform_billing_products(sku),
  remaining_slips integer not null check (remaining_slips>=0),
  grandfathered boolean not null default false,
  primary key(shop_id,starts_at)
);
alter table public.platform_billing_periods enable row level security;
revoke all on public.platform_billing_periods from public,anon,authenticated;
grant select,insert,update on public.platform_billing_periods to service_role;

-- Honor existing paid terms until renewal and offer one included balance
-- through the end of the period already purchased.
insert into public.platform_billing_periods(shop_id,starts_at,ends_at,plan_code,remaining_slips,grandfathered)
select s.shop_id,statement_timestamp(),s.paid_until,s.plan_code,p.monthly_slips,true
from public.platform_billing_state s join public.platform_billing_products p on p.sku=s.plan_code
where s.paid_until>statement_timestamp();

create function public.read_shop_plan_features(p_shop text,p_at timestamptz default statement_timestamp())
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object(
    'tables', levels.tier>=2,
    'promoters', levels.tier>=3,
    'plan_code', coalesce(period.plan_code,s.plan_code),
    'paid_until',s.paid_until,
    'period_end',case when period.ends_at<s.paid_until and not exists (
      select 1 from public.platform_billing_periods x where x.shop_id=p_shop and x.starts_at>period.starts_at
    ) then s.paid_until else period.ends_at end,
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
revoke all on function public.read_shop_plan_features(text,timestamptz) from public,anon,authenticated;
grant execute on function public.read_shop_plan_features(text,timestamptz) to service_role;

create view public.platform_current_billing_plans with (security_invoker=true) as
select s.shop_id,coalesce(p.plan_code,s.plan_code) as plan_code,s.paid_until
from public.platform_billing_state s
left join lateral (
  select plan_code from public.platform_billing_periods p
  where p.shop_id=s.shop_id and p.starts_at<=statement_timestamp()
  order by p.starts_at desc limit 1
) p on true;
revoke all on public.platform_current_billing_plans from public,anon,authenticated;
grant select on public.platform_current_billing_plans to service_role;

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

  update public.platform_billing_orders set paid_at = clock_timestamp(), transaction_ref = p_ref where id = bill.id;
  insert into public.platform_billing_state (shop_id) values (p_shop) on conflict (shop_id) do nothing;
  select * into strict entitlement from public.platform_billing_state where shop_id = p_shop for update;

  if bill.slip_credits > 0 then
    update public.platform_billing_state set slip_balance = slip_balance + bill.slip_credits where shop_id = p_shop;
  else
    paid_at_now := clock_timestamp();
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
  return 'PAID';
exception when unique_violation then
  if exists (select 1 from public.platform_billing_orders where transaction_ref = p_ref) then return 'DUPLICATE_SLIP'; end if;
  raise;
end;
$$;

create or replace function public.debit_platform_slip_credit()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  trial_ends timestamptz;
  entitlement public.platform_billing_state%rowtype;
  active_period timestamptz;
  used_at timestamptz;
begin
  if new.shop_id = 'SHOP_000' or not exists (select 1 from public.platform_billing_receiver where enabled) then return new; end if;
  select trial_ends_at into trial_ends from public.platform_shop_plan_requests
    where shop_id = new.shop_id and plan_code = 'free';
  if trial_ends is null and not exists (
    select 1 from public.platform_billing_state where shop_id = new.shop_id
  ) then return new; end if;

  insert into public.platform_billing_state (shop_id) values (new.shop_id) on conflict (shop_id) do nothing;
  select * into strict entitlement from public.platform_billing_state where shop_id = new.shop_id for update;
  used_at := clock_timestamp();
  if entitlement.paid_until>used_at then
    select starts_at into active_period from public.platform_billing_periods
      where shop_id=new.shop_id and starts_at<=used_at order by starts_at desc limit 1;
    update public.platform_billing_periods set remaining_slips=remaining_slips-1
      where shop_id=new.shop_id and starts_at=active_period and remaining_slips>0;
    if found then return new; end if;
  end if;
  if trial_ends > used_at and entitlement.trial_slips_used < 30 and entitlement.plan_code is null then
    update public.platform_billing_state set trial_slips_used = trial_slips_used + 1 where shop_id = new.shop_id;
  elsif entitlement.slip_balance > 0 then
    update public.platform_billing_state set slip_balance = slip_balance - 1 where shop_id = new.shop_id;
  else
    raise exception using errcode = 'P7201', message = 'SLIP_QUOTA_EXHAUSTED';
  end if;
  return new;
end;
$$;


-- Take the eligibility decision when a bill is accepted. Settlement can
-- continue using the stored referral even after a downgrade.
create function shop_finance_private.enforce_bill_plan()
returns trigger language plpgsql security definer set search_path='' as $$
declare
  features jsonb;
begin
  features := public.read_shop_plan_features(new.shop_id,clock_timestamp());
  if not (features->>'tables')::boolean and (coalesce(new.cash_table,false) or coalesce(new.player_scanned_table,false)) then
    raise exception 'PLAN_TABLES_REQUIRED' using errcode='P7202';
  end if;
  if not (features->>'promoters')::boolean then
    new.daily_referral_recorded := true;
    new.daily_referrer_uid := null;
  end if;
  return new;
end $$;
revoke all on function shop_finance_private.enforce_bill_plan() from public,anon,authenticated,service_role;
create trigger zz_enforce_bill_plan before insert on public.bets
  for each row execute function shop_finance_private.enforce_bill_plan();

create function shop_finance_private.enforce_referral_claim_plan()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if not (public.read_shop_plan_features(new.shop_id,clock_timestamp())->>'promoters')::boolean then return null; end if;
  return new;
end $$;
revoke all on function shop_finance_private.enforce_referral_claim_plan() from public,anon,authenticated,service_role;
create trigger enforce_referral_claim_plan before insert on shop_finance_private.player_referral_days
  for each row execute function shop_finance_private.enforce_referral_claim_plan();

commit;
