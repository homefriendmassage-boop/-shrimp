-- Run with psql in an empty disposable database.
create role anon;
create role authenticated;
create role service_role;
create schema shop_finance_private;
create table public.shops (shop_id text primary key,status text,line_oa_bot_uid text);
create table public.wallet_receiving_accounts(bank_code text,bank_number text,enabled boolean);
create table public.slip_verifications(transaction_ref text);
create table public.wallet_slip_credits(shop_id text);
create table public.platform_shop_plan_requests (
  shop_id text primary key, plan_code text, trial_started_at timestamptz, trial_ends_at timestamptz,
  constraint platform_shop_trial_dates_valid check (trial_ends_at >= trial_started_at)
);
create table public.bets(shop_id text,cash_table boolean,player_scanned_table boolean,daily_referral_recorded boolean,daily_referrer_uid text);
create table shop_finance_private.player_referral_days(shop_id text);
\ir ../supabase/migrations/20261112075800_platform_billing.sql
\ir ../supabase/migrations/20261112080700_gate_platform_billing.sql

insert into shops values('SHOP_001','active'),('SHOP_002','active'),('SHOP_003','active'),('SHOP_004','active');
insert into platform_billing_state(shop_id,plan_code,paid_until,slip_balance)
values('SHOP_001','pro',clock_timestamp()+interval '1 day',3);
insert into platform_shop_plan_requests values('SHOP_004','free',now(),now()+interval '10 days');
insert into platform_billing_receiver(transfer_method,transfer_number,recipient_name,verified_bank_code,verified_bank_number,enabled)
values('promptpay','1234567890','Test','001','1234567890',true);
\ir ../supabase/migrations/20261122161000_extend_platform_shop_plan.sql
\ir ../supabase/migrations/20261212210000_shop_plan_tiers.sql

do $test$
declare
  boundary timestamptz;
  order_id uuid;
  features jsonb;
  blocked boolean:=false;
  trial_boundary timestamptz;
  extension_id uuid:=gen_random_uuid();
  quota_exhausted boolean:=false;
begin
  select paid_until into boundary from platform_billing_state where shop_id='SHOP_001';
  order_id := (public.create_platform_billing_order('SHOP_001','basic')).id;
  assert public.settle_platform_billing_order('SHOP_001',order_id,'down',1490,'001','1234567890',clock_timestamp())='PAID';
  assert public.settle_platform_billing_order('SHOP_001',order_id,'down',1490,'001','1234567890',clock_timestamp())='ALREADY_PAID';
  assert (public.read_shop_plan_features('SHOP_001',boundary-interval '1 second')->>'promoters')::boolean;
  features:=public.read_shop_plan_features('SHOP_001',boundary);
  assert features->>'plan_code'='basic' and (features->>'tables')::boolean and not (features->>'promoters')::boolean;
  assert features->>'monthly_remaining'='300';
  assert public.read_shop_plan_features('SHOP_001')->>'next_plan'='basic';
  assert (select count(*)=2 from platform_billing_periods where shop_id='SHOP_001');

  insert into bets values('SHOP_001',false,false,true,'old-winner-referral');
  update platform_billing_periods set starts_at=starts_at-interval '2 days',ends_at=ends_at-interval '2 days'
    where shop_id='SHOP_001' and plan_code='pro';
  update platform_billing_periods set starts_at=clock_timestamp()-interval '1 second'
    where shop_id='SHOP_001' and plan_code='basic';
  insert into bets values('SHOP_001',true,false,true,'new-bill-referral');
  insert into shop_finance_private.player_referral_days values('SHOP_001');
  assert (select daily_referrer_uid from bets where shop_id='SHOP_001' and not cash_table)='old-winner-referral';
  assert (select daily_referrer_uid is null from bets where shop_id='SHOP_001' and cash_table);
  assert not exists(select from shop_finance_private.player_referral_days where shop_id='SHOP_001');

  update platform_billing_periods set remaining_slips=1 where shop_id='SHOP_001' and plan_code='basic';
  insert into wallet_slip_credits values('SHOP_001');
  assert (select slip_balance from platform_billing_state where shop_id='SHOP_001')=3;
  assert public.read_shop_plan_features('SHOP_001')->>'monthly_remaining'='0';
  insert into wallet_slip_credits values('SHOP_001');
  assert (select slip_balance from platform_billing_state where shop_id='SHOP_001')=2;
  insert into wallet_slip_credits values('SHOP_004');
  assert (select trial_slips_used from platform_billing_state where shop_id='SHOP_004')=1;
  select trial_ends_at into trial_boundary from platform_shop_plan_requests where shop_id='SHOP_004';
  assert public.extend_platform_shop_plan('SHOP_004',3,'test extension','manager',extension_id)->>'code'='EXTENDED';
  assert public.extend_platform_shop_plan('SHOP_004',3,'test extension','manager',extension_id)->>'code'='EXTENDED';
  assert (select trial_ends_at=trial_boundary+interval '72 hours' from platform_shop_plan_requests where shop_id='SHOP_004');
  assert (select trial_slips_used from platform_billing_state where shop_id='SHOP_004')=1;
  update platform_billing_state set trial_slips_used=29 where shop_id='SHOP_004';
  insert into wallet_slip_credits values('SHOP_004');
  begin
    insert into wallet_slip_credits values('SHOP_004');
  exception when sqlstate 'P7201' then
    quota_exhausted:=true;
  end;
  assert quota_exhausted;
  assert (select trial_slips_used from platform_billing_state where shop_id='SHOP_004')=30;

  order_id := (public.create_platform_billing_order('SHOP_002','starter')).id;
  assert public.settle_platform_billing_order('SHOP_002',order_id,'starter',990,'001','1234567890',clock_timestamp())='PAID';
  assert public.read_shop_plan_features('SHOP_002',clock_timestamp())->>'monthly_remaining'='100';
  begin
    insert into bets values('SHOP_002',true,false,true,null);
  exception when sqlstate 'P7202' then
    blocked:=true;
  end;
  assert blocked;
  insert into bets values('SHOP_002',false,false,true,null);
  order_id := (public.create_platform_billing_order('SHOP_002','pro')).id;
  assert public.settle_platform_billing_order('SHOP_002',order_id,'upgrade',2490,'001','1234567890',clock_timestamp())='PAID';
  assert public.read_shop_plan_features('SHOP_002',clock_timestamp())->>'monthly_remaining'='500';
  assert (public.read_shop_plan_features('SHOP_003')->>'promoters')::boolean;
end;
$test$;

-- Managed onboarding and awards use the same paid-period ledger.
create table public.platform_shop_invites (
  invite_id uuid primary key default gen_random_uuid(),
  created_by text not null, own_branch boolean not null default false,
  expires_at timestamptz not null default now()+interval '2 days',
  shop_id text unique, referrer_shop_id text, redeemed_by text
);
create table public.users (uid text,shop_id text,member_id text,role text,status text);
\ir ../supabase/migrations/20261213090000_managed_shop_branches.sql

do $branch_test$
declare
  request_id uuid;
  branch_invite uuid;
  old_end timestamptz;
  reward jsonb;
begin
  insert into users values('owner','SHOP_001','M0000','Admin','Active');
  assert public.manage_platform_branch_request('SHOP_001','intruder',false) is null;
  assert public.manage_platform_branch_request('SHOP_001','platform-admin',true) is null;
  request_id := public.manage_platform_branch_request('SHOP_001','owner',false);
  assert request_id is not null;
  assert public.manage_platform_branch_request('SHOP_001','owner',false)=request_id;
  assert not exists(select 1 from platform_shop_invites);
  branch_invite := public.manage_platform_branch_request('SHOP_001','platform-admin',true);
  assert (select created_by='owner' and own_branch from platform_shop_invites where invite_id=branch_invite);
  assert public.manage_platform_branch_request('SHOP_001','platform-admin',true)=branch_invite;

  insert into shops values('SHOP_021','Inactive',null),('SHOP_022','active','oa-new'),('SHOP_023','active','oa-self');
  update platform_shop_invites set shop_id='SHOP_021',redeemed_by='owner' where invite_id=branch_invite;
  assert public.grant_platform_pro_reward('SHOP_021','platform-admin')->>'code'='REWARD_SHOP_NOT_READY';
  update shops set line_oa_bot_uid='oa-branch' where shop_id='SHOP_021';
  reward := public.grant_platform_pro_reward('SHOP_021','platform-admin');
  assert reward->>'code'='OK';
  assert (reward->>'ends_at')::timestamptz-(reward->>'starts_at')::timestamptz=interval '30 days';
  assert (select status='active' from shops where shop_id='SHOP_021');
  assert public.read_shop_plan_features('SHOP_021',clock_timestamp())->>'monthly_remaining'='500';
  assert public.grant_platform_pro_reward('SHOP_021','platform-admin')=reward;

  insert into platform_shop_invites(created_by,shop_id,referrer_shop_id,redeemed_by)
    values('owner','SHOP_022','SHOP_001','new-owner'),('owner','SHOP_023','SHOP_001','owner');
  select paid_until into old_end from platform_billing_state where shop_id='SHOP_001';
  reward := public.grant_platform_pro_reward('SHOP_022','platform-admin');
  assert reward->>'code'='OK';
  assert (reward->>'starts_at')::timestamptz=old_end;
  assert public.read_shop_plan_features('SHOP_001',old_end)->>'plan_code'='pro';
  assert public.read_shop_plan_features('SHOP_001',old_end)->>'monthly_remaining'='500';
  assert public.grant_platform_pro_reward('SHOP_022','platform-admin')=reward;
  assert public.grant_platform_pro_reward('SHOP_023','platform-admin')->>'code'='REWARD_NOT_ELIGIBLE';
end;
$branch_test$;
