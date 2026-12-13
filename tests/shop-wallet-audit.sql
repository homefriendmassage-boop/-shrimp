create role anon;
create role authenticated;
create role service_role;
create table public.users(shop_id text,uid text,member_id text,role text,status text,credit_balance numeric);
create table public.transactions(shop_id text,target_id text,target_type text,cash_table_no text,type text,amount numeric,created_at timestamptz);
create table public.wallet_slip_credits(shop_id text,uid text,credited_at timestamptz,amount numeric);
\ir ../supabase/migrations/20261213120000_shop_wallet_audit.sql
insert into users values
  ('SHOP_005','one','M0001','Promoter','Active',5000),
  ('SHOP_005','two','M0002','Customer','Inactive',25),
  ('SHOP_005','three','M0003','Backer','Active',900),
  ('SHOP_999','one','M0001','Promoter','Active',9000);
insert into transactions values
  ('SHOP_005','M0001','user',null,'deposit',5000,now()),
  ('SHOP_999','M0001','user',null,'deposit',9000,now());
insert into wallet_slip_credits values ('SHOP_005','one',now(),5000),('SHOP_999','one',now(),9000);
do $test$
declare
  audit jsonb := public.read_shop_wallet_audit('SHOP_005');
  member jsonb := public.read_shop_wallet_audit('SHOP_005','M0001');
begin
  assert audit->>'total'='5025' and audit->>'count'='2';
  assert (audit->'accounts'->0->>'member_id')='M0001';
  assert jsonb_array_length(member->'accounts')=1;
  assert jsonb_array_length(member->'accounts'->0->'movements')=1;
  assert jsonb_array_length(member->'accounts'->0->'slips')=1;
  assert public.read_shop_wallet_audit('SHOP_005','M0003')->'accounts'='[]';
  assert not has_function_privilege('anon','public.read_shop_wallet_audit(text,text,integer)','execute');
end;
$test$;

create schema shop_finance_private;
alter table users add column commission_balance numeric;
create table public.referral_wallet_entries(shop_id text,referrer_uid text,credited_at timestamptz,type text,amount numeric);
create table public.topup_requests(id integer,shop_id text,uid text,type text,status text,created_at timestamptz,amount numeric);
create table shop_finance_private.bonus_withdrawals(shop_id text,request_id integer,approved_at timestamptz);
\ir ../supabase/migrations/20261213170000_shop_balance_reports.sql
update users set commission_balance=300 where role='Promoter';
update users set commission_balance=20 where role='Customer';
insert into users(shop_id,uid,member_id,role,status,credit_balance,commission_balance)
select 'SHOP_005','extra-'||n,'M'||lpad(n::text,4,'0'),'Customer','Active',1,0
from generate_series(10,49) n;
insert into referral_wallet_entries values ('SHOP_005','one',now(),'ค่าแนะนำ',400),('SHOP_999','one',now(),'ค่าแนะนำ',600);
insert into topup_requests values (1,'SHOP_005','one','ถอนโบนัส','Approved',now(),100);
do $test$
declare
  wallet jsonb := public.read_shop_balance_report('SHOP_005','wallet',null,0,true);
  bonus jsonb := public.read_shop_balance_report('SHOP_005','bonus','M0001',0,false);
begin
  assert wallet->>'total'='5065' and wallet->>'count'='42';
  assert jsonb_array_length(wallet->'accounts')=42;
  assert wallet->'accounts'->0='{"member_id":"M0001","balance":5000}'::jsonb;
  assert bonus->>'total'='300' and bonus->>'count'='1';
  assert jsonb_array_length(bonus->'accounts'->0->'movements')=2;
  assert not has_function_privilege('anon','public.read_shop_balance_report(text,text,text,integer,boolean)','execute');
end;
$test$;
