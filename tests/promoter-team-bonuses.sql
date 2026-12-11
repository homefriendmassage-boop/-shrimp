-- Run only in an empty disposable PostgreSQL 17 database:
-- psql -v ON_ERROR_STOP=1 -f tests/promoter-team-bonuses.sql
create role anon;
create role authenticated;
create role service_role;
create schema shop_finance_private;
create table public.shops (shop_id text primary key, status text);
create table public.users (shop_id text, uid text, member_id text, role text, status text, display_name text, commission_balance numeric, referrer_uid text, primary key(shop_id,uid));
create table public.membership_applications (shop_id text, line_uid text, referral_member_id text, requested_at timestamptz);
create table public.system_settings (shop_id text, comm_rate numeric);
create table public.rounds (shop_id text,round_id text,status text,settled_at timestamptz);
create table public.bets (shop_id text, bet_id uuid primary key,uid text,round_id text,amount numeric,created_at timestamptz,
  daily_referral_recorded boolean,daily_referrer_uid text,status text,play_mode text,cash_table boolean,player_scanned_table boolean,payout numeric);
create table shop_finance_private.player_referral_days (shop_id text,player_uid text,business_day date,referrer_uid text,claimed_at timestamptz);
create table public.referral_commission_credits (shop_id text, bet_id uuid, round_id text, referrer_uid text,
  amount numeric check(amount>0), credited_at timestamptz default statement_timestamp(), primary key(shop_id,bet_id));
grant select on public.referral_commission_credits to service_role;

\ir ../supabase/migrations/20261211060000_promoter_team_bonuses.sql

create trigger credit_referrals_test after update of status on public.rounds
  for each row when (new.status='Ended' and old.status is distinct from new.status)
  execute function shop_finance_private.credit_round_referrals();

do $test$
declare
  r jsonb;
  month_now date := shop_finance_private.promoter_month(clock_timestamp());
  next_month date := (month_now+interval '1 month')::date;
  next_cutoff timestamptz := (next_month+time '06:00') at time zone 'Asia/Bangkok';
  bands jsonb := '[{"threshold":100000,"extra_rate":0.005},{"threshold":200000,"extra_rate":0.0075},{"threshold":300000,"extra_rate":0.01}]';
begin
  insert into shops values('SHOP_A','active'),('SHOP_B','active');
  insert into system_settings values('SHOP_A',0.02),('SHOP_B',0.02);
  insert into users
    select 'SHOP_A',x.uid,x.member_id,x.role,'Active',x.uid,0,null
    from (values('admin','M0000','Admin'),('head_a','M0001','Promoter'),('head_c','M0002','Promoter'),
      ('child','M0003','Promoter'),('unassigned','M0004','Promoter'),('outsider','M0005','Operator'),
      ('old','M0006','Customer'),('new','M0007','Customer'),('legacy','M0008','Customer')) x(uid,member_id,role);
  insert into users values('SHOP_B','foreign','M0009','Promoter','Active','foreign',0,null);

  assert public.manage_promoter_team('SHOP_A','admin','enable','M0001',null,null,null,null,false)->>'code'='TEAM_ACCESS_REQUIRED';
  assert public.manage_promoter_team('SHOP_A','outsider','read',null,null,null,null,null,true)->>'code'='TEAM_ACCESS_REQUIRED';
  assert public.manage_promoter_team('SHOP_A','admin','enable','M0001',null,null,null,null,true)->>'code'='OK';
  assert public.manage_promoter_team('SHOP_A','admin','enable','M0002',null,null,null,null,true)->>'code'='OK';
  assert public.manage_promoter_team('SHOP_A','head_a','assign','M0009',null,.01,bands,null,false)->>'code'='TEAM_PROMOTER_REQUIRED';
  assert public.manage_promoter_team('SHOP_A','head_a','assign','M0002',null,.01,bands,null,false)->>'code'='TEAM_SINGLE_LEVEL';
  assert public.manage_promoter_team('SHOP_A','head_a','assign','M0003',null,.015,bands,null,false)->>'code'='TEAM_RATE_INVALID';

  insert into shop_finance_private.player_referral_days values ('SHOP_A','legacy',current_date,'child',clock_timestamp()-interval '1 day');
  assert public.manage_promoter_team('SHOP_A','head_a','assign','M0003',null,.01,bands,null,false)->>'code'='OK';
  insert into shop_finance_private.player_referral_days values ('SHOP_A','old',current_date,'child',clock_timestamp());
  assert public.manage_promoter_team('SHOP_A','head_c','assign','M0003',null,.01,'[]',null,false)->>'code'='TEAM_ADMIN_TRANSFER_REQUIRED';
  assert public.manage_promoter_team('SHOP_A','head_a','assign','M0003',null,.01,'[]',null,false)->>'code'='OK';
  assert (select tiers from shop_finance_private.promoter_team_targets where leader_uid='head_a' and effective_month=month_now)=bands;
  assert (select tiers from shop_finance_private.promoter_team_targets where leader_uid='head_a' and effective_month=next_month)='[]';
  assert public.manage_promoter_team('SHOP_A','admin','assign','M0003','M0002',.005,'[]',null,true)->>'code'='OK';
  insert into shop_finance_private.player_referral_days values
    ('SHOP_A','new',current_date,'child',clock_timestamp()), ('SHOP_A','old',current_date+1,'child',clock_timestamp()),
    ('SHOP_A','new',current_date+1,'unassigned',clock_timestamp());

  insert into rounds values('SHOP_A','1','Closed',next_cutoff-interval '1 second'),
    ('SHOP_A','2','Closed',next_cutoff);
  insert into bets values
    ('SHOP_A','00000000-0000-0000-0000-000000000001','old','1',110000,clock_timestamp(),true,'child','Win','private',false,false,220000),
    ('SHOP_A','00000000-0000-0000-0000-000000000002','new','1',10000,clock_timestamp(),true,'child','Win','table',true,true,20000),
    ('SHOP_A','00000000-0000-0000-0000-000000000003','legacy','1',10000,clock_timestamp(),true,'child','Win','private',false,false,20000),
    ('SHOP_A','00000000-0000-0000-0000-000000000004','old','1',100,clock_timestamp(),true,'child','Lose','private',false,false,0),
    ('SHOP_A','00000000-0000-0000-0000-000000000005','old','1',100,clock_timestamp(),true,'child','Win','table',true,false,200),
    ('SHOP_A','00000000-0000-0000-0000-000000000006','new','1',1000,clock_timestamp(),true,'unassigned','Win','private',false,false,2000),
    ('SHOP_A','00000000-0000-0000-0000-000000000007','old','2',10000,clock_timestamp(),true,'child','Win','private',false,false,20000);
  update rounds set status='Ended' where round_id='1';

  assert (select count(*) from referral_commission_credits)=4;
  assert (select sum(amount) from referral_commission_credits)=2620;
  assert (select sum(amount) from referral_wallet_entries)=2620;
  assert (select commission_balance from users where uid='child')=1400;
  assert (select commission_balance from users where uid='head_a')=1050;
  assert (select commission_balance from users where uid='head_c')=150;
  assert (select commission_balance from users where uid='unassigned')=20;
  assert (select amount from referral_wallet_entries where type='โบนัสทีมแนะนำ')=50;
  assert (select stake from shop_finance_private.promoter_team_months where leader_uid='head_a' and month=month_now)=110000;
  assert (select stake from shop_finance_private.promoter_team_months where leader_uid='head_c' and month=month_now)=10000;

  r := public.manage_promoter_team('SHOP_A','head_c','read',null,null,null,null,null,false);
  assert jsonb_array_length(r->'rows')=1;
  r := public.manage_promoter_team('SHOP_A','child','read',null,null,null,null,null,false);
  assert jsonb_array_length(r->'rows')=2;
  assert r->'rows'->0->'leader_amount'='null'::jsonb;
  assert public.manage_promoter_team('SHOP_A','admin','read',null,null,null,null,null,true)->>'code'='OK';

  update rounds set status='Closed' where round_id='1';
  update rounds set status='Ended' where round_id='1';
  assert (select sum(commission_balance) from users)=2620;
  update rounds set status='Ended' where round_id='2';
  assert (select stake from shop_finance_private.promoter_team_months where leader_uid='head_a' and month=next_month)=10000;
  assert (select bonus_amount from shop_finance_private.promoter_team_months where leader_uid='head_a' and month=next_month)=0;
  assert (select commission_balance from users where uid='head_a')=1150;

  assert shop_finance_private.promoter_tier_bonus(98000,108000,bands,.01)=40;
  assert shop_finance_private.promoter_tier_bonus(0,350000,bands,.01)=1750;
  assert shop_finance_private.promoter_month(next_cutoff-interval '1 second')=month_now;
  assert shop_finance_private.promoter_month(next_cutoff)=next_month;
end;
$test$;

set role service_role;
do $service_role$
begin
  assert public.manage_promoter_team('SHOP_A','admin','read',null,null,null,null,null,true)->>'code'='OK';
  assert (select sum(amount) from public.referral_wallet_entries)=2820;
end;
$service_role$;
reset role;

\ir ../supabase/migrations/20261211160000_use_promoter_role_for_team_access.sql

do $team_role$
declare
  r jsonb;
begin
  -- This Promoter was never added to the old leader list.
  r := public.manage_promoter_team('SHOP_A','unassigned','read',null,null,null,null,null,false);
  assert (r->>'can_manage')::boolean;
  assert public.manage_promoter_team('SHOP_A','unassigned','assign','M0004',null,.01,'[]',null,false)->>'code'='TEAM_SINGLE_LEVEL';
  assert public.manage_promoter_team('SHOP_A','unassigned','assign','M0009',null,.01,'[]',null,false)->>'code'='TEAM_PROMOTER_REQUIRED';
  r := public.manage_promoter_team('SHOP_A','child','read',null,null,null,null,null,false);
  assert not (r->>'can_manage')::boolean;
  assert public.manage_promoter_team('SHOP_A','child','assign','M0004',null,.01,'[]',null,false)->>'code'='TEAM_MEMBER_MUST_LEAVE';
  assert public.manage_promoter_team('SHOP_A','child','remove','M0003',null,null,null,null,false)->>'code'='TEAM_MEMBER_MUST_LEAVE';
  assert public.manage_promoter_team('SHOP_A','admin','assign','M0004','M0003',.01,'[]',null,true)->>'code'='TEAM_MEMBER_MUST_LEAVE';
  assert public.manage_promoter_team('SHOP_A','admin','remove','M0003',null,null,null,null,true)->>'code'='OK';
  assert public.manage_promoter_team('SHOP_A','child','assign','M0004',null,.01,'[]',null,false)->>'code'='OK';
  assert public.manage_promoter_team('SHOP_A','admin','assign','M0003','M0002',.01,'[]',null,true)->>'code'='TEAM_SINGLE_LEVEL';
  -- Moving accounts out of a team affects future referral pairs only.
  assert (select leader_uid from shop_finance_private.promoter_team_referrals
    where shop_id='SHOP_A' and player_uid='old' and promoter_uid='child')='head_a';
  assert (select sum(amount) from referral_wallet_entries)=2820;
end;
$team_role$;

\ir ../supabase/migrations/20261211190000_require_promoter_team_consent.sql

do $team_consent$
declare
  r jsonb;
  request_one text;
  request_two text;
begin
  insert into users values
    ('SHOP_A','another','M0010','Promoter','Active','another',0,null),
    ('SHOP_A','victim','M0011','Promoter','Active','victim',0,null);
  insert into membership_applications values ('SHOP_A','another','M0002',clock_timestamp());
  r := public.manage_promoter_team('SHOP_A','head_a','assign','M0010',null,.01,'[]',null,false);
  assert r->>'state'='AwaitingConsent';
  assert not exists (select 1 from shop_finance_private.current_promoter_team_assignments
    where shop_id='SHOP_A' and promoter_uid='another');
  select id::text into request_one from shop_finance_private.promoter_team_requests where promoter_uid='another';
  assert public.manage_promoter_team('SHOP_A','head_c','assign','M0010',null,.01,'[]',null,false)->>'code'='TEAM_REQUEST_EXISTS';
  assert public.manage_promoter_team('SHOP_A','admin','approve',request_one,null,null,null,null,true)->>'code'='TEAM_CONSENT_REQUIRED';
  assert public.manage_promoter_team('SHOP_A','head_a','consent',request_one,null,null,null,null,false)->>'code'='TEAM_REQUEST_INVALID';
  assert public.manage_promoter_team('SHOP_A','admin','consent',request_one,null,null,null,null,true)->>'code'='TEAM_REQUEST_INVALID';
  r := public.manage_promoter_team('SHOP_A','admin','read',null,null,null,null,null,true);
  assert r->'requests'->0->>'signup_referrer_id'='M0002';
  r := public.manage_promoter_team('SHOP_A','another','read',null,null,null,null,null,false);
  assert (r->'requests'->0->>'recipient')::boolean;
  r := public.manage_promoter_team('SHOP_A','victim','read',null,null,null,null,null,false);
  assert jsonb_array_length(r->'requests')=0;
  assert public.manage_promoter_team('SHOP_A','another','consent',request_one,null,null,null,null,false)->>'state'='AwaitingApproval';
  assert not exists (select 1 from shop_finance_private.current_promoter_team_assignments
    where shop_id='SHOP_A' and promoter_uid='another');
  assert public.manage_promoter_team('SHOP_A','admin','approve',request_one,'M0002',.02,'[]',null,true)->>'state'='Approved';
  assert (select leader_uid='head_a' and base_rate=.01
    from shop_finance_private.current_promoter_team_assignments where shop_id='SHOP_A' and promoter_uid='another');
  assert public.manage_promoter_team('SHOP_A','admin','approve',request_one,null,null,null,null,true)->>'code'='TEAM_CONSENT_REQUIRED';
  assert public.manage_promoter_team('SHOP_A','admin','assign','M0010','M0002',.005,'[]',null,true)->>'state'='AwaitingConsent';
  select id::text into request_two from shop_finance_private.promoter_team_requests
    where promoter_uid='another' and state='AwaitingConsent';
  assert public.manage_promoter_team('SHOP_A','another','decline',request_two,null,null,null,null,false)->>'state'='Rejected';
  assert (select leader_uid from shop_finance_private.current_promoter_team_assignments where shop_id='SHOP_A' and promoter_uid='another')='head_a';
  assert (select leader_uid from shop_finance_private.promoter_team_referrals
    where shop_id='SHOP_A' and player_uid='old' and promoter_uid='child')='head_a';
  assert (select sum(amount) from referral_wallet_entries)=2820;
end;
$team_consent$;
