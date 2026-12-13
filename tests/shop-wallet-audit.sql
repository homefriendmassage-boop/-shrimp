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
