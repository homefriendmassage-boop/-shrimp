-- Run only in an empty disposable PostgreSQL 17 database:
-- psql -v ON_ERROR_STOP=1 -f tests/promoter-team-bonuses.sql
create role anon;
create role authenticated;
create role service_role;
create schema shop_finance_private;
create table public.shops (shop_id text primary key, status text, shop_name text, line_oa_bot_uid text);
create table public.users (shop_id text, uid text, member_id text, role text, status text, display_name text, commission_balance numeric, referrer_uid text, primary key(shop_id,uid));
create sequence public.test_member_number start 20;
create table public.membership_applications (shop_id text, line_uid text, referral_member_id text,
  requested_at timestamptz, display_name text, profile_pic text, state text,
  member_id text default ('M'||lpad(nextval('public.test_member_number')::text,4,'0')), unique(shop_id,line_uid));
create table public.shop_oa_member_links (shop_id text,member_uid text,bot_uid text,oa_uid text,
  primary key(shop_id,member_uid), unique(shop_id,bot_uid,oa_uid));
create function public.resolve_shop_oa_member(p_shop text,p_oa_uid text) returns text language sql as $$
  select l.member_uid from public.shop_oa_member_links l join public.shops s using(shop_id)
    where l.shop_id=p_shop and l.oa_uid=p_oa_uid and l.bot_uid=s.line_oa_bot_uid
$$;
create function public.resolve_shop_oa_recipient(p_shop text,p_member text) returns text language sql as $$
  select l.oa_uid from public.shop_oa_member_links l join public.shops s using(shop_id)
    where l.shop_id=p_shop and l.member_uid=p_member and l.bot_uid=s.line_oa_bot_uid
$$;
create function public.test_member_profile() returns trigger language plpgsql as $$
begin
  if new.state='Approved' then
    insert into public.users values(new.shop_id,new.line_uid,new.member_id,'Customer','Active',new.display_name,0,new.referral_member_id);
  end if;
  return new;
end;
$$;
create trigger test_member_profile after insert on public.membership_applications
  for each row execute function public.test_member_profile();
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

\ir ../supabase/migrations/20261211200000_invite_new_promoters.sql

do $signup_invite$
declare
  leader text := 'U'||repeat('a',32);
  newcomer text := 'U'||repeat('b',32);
  existing text := 'U'||repeat('c',32);
  other text := 'U'||repeat('d',32);
  recipient text := 'U'||repeat('e',32);
  pending text := 'U'||repeat('f',32);
  bot text := 'U'||repeat('9',32);
  result jsonb;
  token uuid;
  native_invite uuid;
begin
  insert into shops values('SHOP_C','active','central',null),('SHOP_D','active','native',bot);
  insert into system_settings values('SHOP_C',.02),('SHOP_D',.02);
  insert into users values
    ('SHOP_C',leader,'M0001','Promoter','Active','leader',0,null),
    ('SHOP_C',existing,'M0002','Customer','Active','existing',0,null),
    ('SHOP_D',leader,'M0001','Promoter','Active','leader',0,null),
    ('SHOP_D',existing,'M0002','Customer','Active','legacy',0,null);
  insert into membership_applications(shop_id,line_uid,state) values('SHOP_C',pending,'Pending');

  result := public.manage_promoter_signup_invite('SHOP_C',leader,'issue',false,null,.01,
    '[{"threshold":100000,"extra_rate":0.005}]',null,null);
  token := (result->>'invite_id')::uuid;
  assert token is not null;
  assert public.manage_promoter_signup_invite('SHOP_D',newcomer,'accept',false,token,null,null,null,null)->>'code'='TEAM_INVITE_INVALID';
  assert public.manage_promoter_signup_invite('SHOP_C',existing,'accept',false,token,null,null,null,null)->>'code'='TEAM_INVITE_EXISTING_MEMBER';
  assert public.manage_promoter_signup_invite('SHOP_C',pending,'accept',false,token,null,null,null,null)->>'code'='TEAM_INVITE_EXISTING_MEMBER';
  assert public.manage_promoter_signup_invite('SHOP_C',newcomer,'preview',false,token,null,null,null,null)->>'shop_name'='central';
  assert not exists(select 1 from users where shop_id='SHOP_C' and uid=newcomer);
  assert (public.manage_promoter_signup_invite('SHOP_C',newcomer,'accept',false,token,.02,'[]','new member',null)->>'accepted')::boolean;
  assert (select role from users where shop_id='SHOP_C' and uid=newcomer)='Promoter';
  assert (select state from membership_applications where shop_id='SHOP_C' and line_uid=newcomer)='Approved';
  assert (select base_rate from shop_finance_private.current_promoter_team_assignments
    where shop_id='SHOP_C' and promoter_uid=newcomer and leader_uid=leader)=.01;
  assert (public.manage_promoter_signup_invite('SHOP_C',newcomer,'accept',false,token,null,null,null,null)->>'accepted')::boolean;
  assert public.manage_promoter_signup_invite('SHOP_C',other,'accept',false,token,null,null,null,null)->>'code'='TEAM_INVITE_USED';
  assert public.manage_promoter_signup_invite('SHOP_C',newcomer,'issue',false,null,.01,'[]',null,null)->>'code'='TEAM_LEADER_REQUIRED';

  native_invite := (public.manage_promoter_signup_invite('SHOP_D',leader,'issue',true,null,.01,'[]',null,null)->>'invite_id')::uuid;
  assert public.manage_promoter_signup_invite('SHOP_D',recipient,'accept',true,native_invite,null,null,null,null)->>'code'='LEGACY_MEMBERS_NOT_LINKED';
  insert into shop_oa_member_links values ('SHOP_D',leader,bot,leader),('SHOP_D',existing,bot,other);
  assert public.manage_promoter_signup_invite('SHOP_D',recipient,'accept',false,native_invite,null,null,null,null)->>'code'='SHOP_LIFF_REQUIRED';
  assert public.manage_promoter_signup_invite('SHOP_D',other,'accept',true,native_invite,null,null,null,null)->>'code'='TEAM_INVITE_EXISTING_MEMBER';
  assert (public.manage_promoter_signup_invite('SHOP_D',recipient,'accept',true,native_invite,null,null,null,null)->>'accepted')::boolean;
  assert public.resolve_shop_oa_member('SHOP_D',recipient)=recipient;

  token := (public.manage_promoter_signup_invite('SHOP_C',leader,'issue',false,null,.01,'[]',null,null)->>'invite_id')::uuid;
  update shop_finance_private.promoter_signup_invites set expires_at=clock_timestamp()-interval '1 minute' where id=token;
  assert public.manage_promoter_signup_invite('SHOP_C',other,'accept',false,token,null,null,null,null)->>'code'='TEAM_INVITE_EXPIRED';
end;
$signup_invite$;

\ir ../supabase/migrations/20261212150000_promoter_leader_enrollment.sql

do $leader_enrollment$
declare
  shop text := 'SHOP_E';
  admin_uid text := 'U'||repeat('a',32);
  lead_uid text := 'U'||repeat('b',32);
  customer text := 'U'||repeat('c',32);
  promoter text := 'U'||repeat('d',32);
  stranger text := 'U'||repeat('e',32);
  other text := 'U'||repeat('f',32);
  bot text := 'U'||repeat('9',32);
  token uuid;
  request_id text;
  terms jsonb := '[{"threshold":100000,"extra_rate":0.005}]';
  r jsonb;
begin
  insert into shops values(shop,'active','Enrollment fixture',bot);
  insert into system_settings values(shop,.02);
  insert into users values
    (shop,admin_uid,'M0000','Admin','Active','admin',0,null),
    (shop,lead_uid,'M0001','Promoter','Active','leader',0,null),
    (shop,promoter,'M0002','Promoter','Active','promoter',0,null),
    (shop,other,'M0003','Promoter','Active','other',0,null);
  insert into membership_applications(shop_id,line_uid,display_name,state,member_id)
    values(shop,customer,'existing customer','Approved','M0005');
  assert public.manage_promoter_signup_invite(shop,lead_uid,'issue',false,null,.01,terms,null,null)->>'code'='TEAM_LEADER_REQUIRED';
  assert public.manage_promoter_team(shop,lead_uid,'enable','M0001',null,null,null,null,false)->>'code'='TEAM_ACCESS_REQUIRED';
  assert public.manage_promoter_team(shop,admin_uid,'enable','M0001',null,null,null,null,true)->>'code'='OK';
  assert (public.manage_promoter_team(shop,lead_uid,'read',null,null,null,null,null,false)->>'can_manage')::boolean;
  assert not (public.manage_promoter_team(shop,promoter,'read',null,null,null,null,null,false)->>'can_manage')::boolean;

  token := (public.manage_promoter_signup_invite(shop,lead_uid,'issue',false,null,.01,terms,null,null)->>'invite_id')::uuid;
  assert public.manage_promoter_signup_invite(shop,stranger,'accept_existing',true,token,null,null,null,null)->>'code'='LINE_FRIEND_REQUIRED';
  assert not exists (select 1 from users where shop_id=shop and uid=stranger);
  r := public.manage_promoter_signup_invite(shop,customer,'preview',false,token,null,null,null,null);
  assert (r->>'requires_approval')::boolean;
  r := public.manage_promoter_signup_invite(shop,customer,'accept',false,token,null,null,null,null);
  assert r->>'request_state'='AwaitingApproval';
  assert (select role from users where shop_id=shop and uid=customer)='Customer';
  assert not exists(select 1 from shop_finance_private.current_promoter_team_assignments where shop_id=shop and promoter_uid=customer);
  select id::text into request_id from shop_finance_private.promoter_team_requests where shop_id=shop and promoter_uid=customer;
  assert public.manage_promoter_team(shop,admin_uid,'approve',request_id,null,null,null,null,true)->>'state'='Approved';
  assert (select role from users where shop_id=shop and uid=customer)='Promoter';
  assert (select leader_uid from shop_finance_private.current_promoter_team_assignments where shop_id=shop and promoter_uid=customer)=lead_uid;
  assert (public.manage_promoter_signup_invite(shop,customer,'preview',false,token,null,null,null,null)->>'accepted')::boolean;

  token := (public.manage_promoter_signup_invite(shop,lead_uid,'issue',false,null,.01,terms,null,null)->>'invite_id')::uuid;
  assert public.manage_promoter_signup_invite(shop,promoter,'accept',false,token,null,null,null,null)->>'request_state'='AwaitingApproval';
  assert not exists(select 1 from shop_finance_private.current_promoter_team_assignments where shop_id=shop and promoter_uid=promoter);
  select id::text into request_id from shop_finance_private.promoter_team_requests where shop_id=shop and promoter_uid=promoter;
  assert public.manage_promoter_team(shop,admin_uid,'approve',request_id,null,null,null,null,true)->>'state'='Approved';

  token := (public.manage_promoter_signup_invite(shop,lead_uid,'issue',false,null,.01,terms,null,null)->>'invite_id')::uuid;
  assert not (public.manage_promoter_signup_invite(shop,stranger,'preview',false,token,null,null,null,null)->>'requires_approval')::boolean;
  assert public.manage_promoter_signup_invite(shop,stranger,'accept_existing',false,token,null,null,null,null)->>'code'='LINE_FRIEND_REQUIRED';
  assert (public.manage_promoter_signup_invite(shop,stranger,'accept',false,token,null,null,'new',null)->>'accepted')::boolean;
  assert (select role from users where shop_id=shop and uid=stranger)='Promoter';

  token := (public.manage_promoter_signup_invite(shop,lead_uid,'issue',false,null,.01,terms,null,null)->>'invite_id')::uuid;
  insert into shop_oa_member_links values (shop,other,bot,'U'||repeat('8',32));
  assert public.manage_promoter_signup_invite(shop,'U'||repeat('8',32),'accept_existing',true,token,null,null,null,null)->>'request_state'='AwaitingApproval';
  assert (select accepted_by from shop_finance_private.promoter_signup_invites where id=token)=other;
  assert public.manage_promoter_team(shop,admin_uid,'disable','M0001',null,null,null,null,true)->>'code'='OK';
  assert public.manage_promoter_signup_invite(shop,lead_uid,'issue',false,null,.01,terms,null,null)->>'code'='TEAM_LEADER_REQUIRED';
  assert (select leader_uid from shop_finance_private.current_promoter_team_assignments where shop_id=shop and promoter_uid=customer)=lead_uid;
end;
$leader_enrollment$;

\ir ../supabase/migrations/20261212170000_automatic_store_promoter_leaders.sql

do $automatic_leaders$
declare
  shop text := 'SHOP_F';
  manager text := 'U'||repeat('a',32);
  head text := 'U'||repeat('b',32);
  other_head text := 'U'||repeat('c',32);
  customer text := 'U'||repeat('d',32);
  new_line text := 'U'||repeat('e',32);
  token uuid;
  request text;
  denied boolean := false;
begin
  insert into shops (shop_id,status,shop_name) values(shop,'active','Independent promoters');
  insert into system_settings values(shop,.02);
  insert into users(shop_id,uid,member_id,role,status,display_name,commission_balance,referrer_uid) values
    (shop,manager,'M0000','Admin','Active','admin',0,null),
    (shop,head,'M0001','Customer','Active','head',0,null),
    (shop,other_head,'M0002','Promoter','Active','other head',0,null);
  insert into membership_applications(shop_id,line_uid,display_name,state,member_id)
    values(shop,customer,'existing customer','Approved','M0003');

  update users set role='Promoter',promoter_team_only=false where shop_id=shop and uid=head;
  assert (public.manage_promoter_team(shop,head,'read',null,null,null,null,null,false)->>'can_manage')::boolean;
  assert jsonb_array_length(public.manage_promoter_team(shop,manager,'read',null,null,null,null,null,true)->'leaders')=2;
  assert not exists(select 1 from shop_finance_private.promoter_team_leaders where shop_id=shop);
  assert public.manage_promoter_team(shop,manager,'assign','M0002','M0001',.01,'[]',null,true)->>'code'='TEAM_PROMOTER_CANNOT_JOIN';

  token := (public.manage_promoter_signup_invite(shop,head,'issue',false,null,.01,'[]',null,null)->>'invite_id')::uuid;
  assert token is not null;
  assert public.manage_promoter_signup_invite(shop,other_head,'preview',false,token,null,null,null,null)->>'code'='TEAM_PROMOTER_CANNOT_JOIN';
  assert public.manage_promoter_signup_invite(shop,other_head,'accept',false,token,null,null,null,null)->>'code'='TEAM_PROMOTER_CANNOT_JOIN';
  assert public.manage_promoter_signup_invite(shop,customer,'accept',false,token,null,null,null,null)->>'request_state'='AwaitingApproval';
  assert (select role from users where shop_id=shop and uid=customer)='Customer';
  select id::text into request from shop_finance_private.promoter_team_requests where shop_id=shop and promoter_uid=customer;
  assert public.manage_promoter_team(shop,manager,'approve',request,null,null,null,null,true)->>'state'='Approved';
  assert (select role='Promoter' and promoter_team_only from users where shop_id=shop and uid=customer);
  assert not (public.manage_promoter_team(shop,customer,'read',null,null,null,null,null,false)->>'can_manage')::boolean;
  begin
    update users set promoter_team_only=false where shop_id=shop and uid=customer;
  exception when raise_exception then
    denied := sqlerrm='TEAM_PROMOTER_STILL_ASSIGNED';
  end;
  assert denied;

  token := (public.manage_promoter_signup_invite(shop,other_head,'issue',false,null,.01,'[]',null,null)->>'invite_id')::uuid;
  assert public.manage_promoter_signup_invite(shop,customer,'accept',false,token,null,null,null,null)->>'code'='TEAM_PROMOTER_CANNOT_JOIN';
  assert (public.manage_promoter_signup_invite(shop,new_line,'accept',false,token,null,null,'new',null)->>'accepted')::boolean;
  assert (select promoter_team_only from users where shop_id=shop and uid=new_line);

  insert into shop_finance_private.player_referral_days
    values(shop,'transfer-customer',current_date,customer,clock_timestamp());
  assert public.manage_promoter_team(shop,other_head,'transfer','M0003','M0002',null,null,null,false)->>'code'='TEAM_ADMIN_TRANSFER_REQUIRED';
  assert public.manage_promoter_team(shop,head,'transfer','M0003','M0002',null,null,null,false)->>'state'='AwaitingConsent';
  select id::text into request from shop_finance_private.promoter_team_requests
    where shop_id=shop and promoter_uid=customer and state='AwaitingConsent';
  assert public.manage_promoter_team(shop,manager,'approve',request,null,null,null,null,true)->>'code'='TEAM_CONSENT_REQUIRED';
  assert public.manage_promoter_team(shop,head,'consent',request,null,null,null,null,false)->>'code'='TEAM_REQUEST_INVALID';
  assert public.manage_promoter_team(shop,customer,'consent',request,null,null,null,null,false)->>'state'='AwaitingApproval';
  assert (select leader_uid from shop_finance_private.current_promoter_team_assignments where shop_id=shop and promoter_uid=customer)=head;
  assert public.manage_promoter_team(shop,other_head,'approve',request,null,null,null,null,false)->>'code'='TEAM_REQUEST_INVALID';
  assert public.manage_promoter_team(shop,manager,'approve',request,null,null,null,null,true)->>'state'='Approved';
  assert (select leader_uid from shop_finance_private.current_promoter_team_assignments where shop_id=shop and promoter_uid=customer)=other_head;
  assert (select leader_uid from shop_finance_private.promoter_team_referrals where shop_id=shop and player_uid='transfer-customer')=head;
  insert into shop_finance_private.player_referral_days
    values(shop,'new-transfer-customer',current_date,customer,clock_timestamp());
  assert (select leader_uid from shop_finance_private.promoter_team_referrals where shop_id=shop and player_uid='new-transfer-customer')=other_head;

  assert public.manage_promoter_team(shop,manager,'remove','M0003',null,null,null,null,true)->>'code'='OK';
  assert not (public.manage_promoter_team(shop,customer,'read',null,null,null,null,null,false)->>'can_manage')::boolean;
  update users set role='Promoter',promoter_team_only=false where shop_id=shop and uid=customer;
  assert (public.manage_promoter_team(shop,customer,'read',null,null,null,null,null,false)->>'can_manage')::boolean;
  assert (select promoter_team_only from users where shop_id='SHOP_A' and uid='child');
  assert (select sum(amount) from referral_wallet_entries)=2820;
end;
$automatic_leaders$;

create table public.topup_requests (shop_id text,uid text,type text,status text);
alter table shop_finance_private.player_referral_days add primary key(shop_id,player_uid,business_day);
\ir ../supabase/migrations/20261212190000_promoter_exit_handover.sql

do $promoter_exit$
declare
  shop text := 'SHOP_EXIT';
  exit_request uuid;
  old_bill uuid := gen_random_uuid();
  new_bill uuid := gen_random_uuid();
  after_exit_bill uuid := gen_random_uuid();
  first_claim timestamptz := clock_timestamp()-interval '1 hour';
  denied boolean := false;
begin
  insert into shops values(shop,'active');
  insert into system_settings values(shop,.02);
  insert into users(shop_id,uid,member_id,role,status,commission_balance,promoter_team_only)
  values (shop,'manager','M0001','Admin','Active',0,false),(shop,'retiring','M0002','Promoter','Active',80,false),
    (shop,'next','M0003','Promoter','Active',0,false),(shop,'child','M0004','Promoter','Active',0,true),
    (shop,'player','M0005','Customer','Active',0,false),(shop,'stranger','M0006','Customer','Active',0,false);
  insert into shop_finance_private.promoter_team_assignments
    values (shop,'child',first_claim-interval '1 day','retiring',.01);
  insert into shop_finance_private.player_referral_days values(shop,'player',current_date-1,'child',first_claim);
  begin
    update users set role='Customer' where shop_id=shop and uid='retiring';
  exception when raise_exception then
    denied := sqlerrm='PROMOTER_EXIT_REQUIRED';
  end;
  assert denied;
  assert public.manage_promoter_exit(shop,'manager','close_team',true,'M0002',null,80,'{"M0004":"M0003"}','{"M0003":80}')->>'code'='EXIT_TEAM_NOT_EMPTY';
  insert into shop_finance_private.promoter_team_assignments values (shop,'child',clock_timestamp(),'next',.005);
  insert into rounds values(shop,'old','Closed',null);
  insert into bets values(shop,old_bill,'player','old',1000,clock_timestamp(),true,'child','Win','private',false,false,100);
  assert public.manage_promoter_exit(shop,'manager','close_team',true,'M0002',null,80,'{"M0004":"M0003"}','{"M0003":80}')->>'code'='EXIT_BILLS_PENDING';
  update rounds set status='Ended' where shop_id=shop and round_id='old';
  assert (select team_leader_uid from referral_commission_credits where bet_id=old_bill)='retiring';
  assert public.manage_promoter_exit(shop,'manager','close_team',true,'M0002',null,90,'{}','{"M0003":90}')->>'code'='EXIT_ROUTES_REQUIRED';
  assert public.manage_promoter_exit(shop,'manager','close_team',true,'M0002',null,90,'{"M0004":"M0003"}','{"M0003":90}')->>'code'='OK';
  assert (select role='Customer' and commission_balance=0 from users where shop_id=shop and uid='retiring');
  assert (select commission_balance from users where shop_id=shop and uid='next')=90;

  insert into rounds values(shop,'new','Closed',null);
  insert into bets values(shop,new_bill,'player','new',1000,clock_timestamp(),true,'child','Win','private',false,false,100);
  update rounds set status='Ended' where shop_id=shop and round_id='new';
  assert (select team_leader_uid='next' and team_leader_amount=10 from referral_commission_credits where bet_id=new_bill);
  assert (select commission_balance from users where shop_id=shop and uid='child')=20;

  assert public.manage_promoter_exit(shop,'child','submit',false,null,null,20,null,null)->>'code'='OK';
  assert (select role='Promoter' from users where shop_id=shop and uid='child');
  select id into exit_request from shop_finance_private.promoter_exits where shop_id=shop and promoter_uid='child';
  insert into topup_requests values(shop,'child','ถอนโบนัส','Pending');
  assert public.manage_promoter_exit(shop,'manager','approve',true,null,exit_request,20,null,null)->>'code'='EXIT_WITHDRAWAL_PENDING';
  delete from topup_requests where shop_id=shop;
  assert public.manage_promoter_exit(shop,'manager','approve',true,null,exit_request,19,null,null)->>'code'='EXIT_BALANCE_CHANGED';
  assert public.manage_promoter_exit(shop,'manager','approve',true,null,exit_request,20,null,null)->>'code'='OK';
  assert public.manage_promoter_exit(shop,'manager','approve',true,null,exit_request,20,null,null)->>'code'='EXIT_INVALID';
  assert (select role='Customer' and commission_balance=0 from users where shop_id=shop and uid='child');
  assert (select commission_balance from users where shop_id=shop and uid='next')=120;

  perform public.claim_daily_player_referral(shop,'player','M0004');
  perform public.claim_daily_player_referral(shop,'stranger','M0004');
  assert exists(select 1 from shop_finance_private.player_referral_days where shop_id=shop and player_uid='player' and referrer_uid='child'
    and business_day=((statement_timestamp() at time zone 'Asia/Bangkok')-interval '6 hours')::date);
  assert not exists(select 1 from shop_finance_private.player_referral_days where shop_id=shop and player_uid='stranger');
  insert into rounds values(shop,'after_exit','Closed',null);
  insert into bets values(shop,after_exit_bill,'player','after_exit',1000,clock_timestamp(),true,'child','Win','private',false,false,100);
  update rounds set status='Ended' where shop_id=shop and round_id='after_exit';
  assert (select team_leader_uid='next' and amount=10 and team_leader_amount=10 from referral_commission_credits where bet_id=after_exit_bill);
  assert (select commission_balance from users where shop_id=shop and uid='next')=130;
  assert (select sum(leader_amount) from shop_finance_private.promoter_team_months where shop_id=shop and leader_uid='next')=20;
  assert (select sum(leader_amount) from shop_finance_private.promoter_team_months where shop_id=shop and leader_uid='retiring')=10;
  assert (select commission_balance from users where shop_id=shop and uid='child')=0;
end;
$promoter_exit$;
