-- Run only in a disposable test database.
create role anon;
create role authenticated;
create role service_role;
create table public.shops (
  shop_id text primary key, status text, admin_group_id text, membership_notice_recipient_uid text,
  line_oa_token text, line_notifications_enabled boolean, liff_id_admin text
);
create view public.shop_oa_runtime as select * from public.shops;
create table public.users (shop_id text, uid text, profile_pic text, display_name text);
create table public.membership_applications(shop_id text,line_uid text,profile_pic text,display_name text);
create table public.topup_requests (
  id integer generated always as identity primary key,
  shop_id text, status text, type text, member_id text, uid text, amount numeric, display_name text, created_at timestamptz not null default now()
);
\ir ../supabase/migrations/20261213100000_shop_staff_wallet_notices.sql
\ir ../supabase/migrations/20261213150000_wallet_notice_details.sql
\ir ../supabase/migrations/20261213160000_wallet_notice_profile.sql
\ir ../supabase/migrations/20261213190000_wallet_notice_oa_profiles.sql

do $test$
declare
  group_id text:='C'||repeat('a',32);
  owner_id text:='U'||repeat('b',32);
  wallet_id integer;
  wallet_key uuid;
begin
  assert public.wallet_notice_deadline('2026-12-12 02:00+07','10:00','22:00')='2026-12-12 10:30+07'::timestamptz;
  assert public.wallet_notice_deadline('2026-12-12 21:50+07','10:00','22:00')='2026-12-13 10:20+07'::timestamptz;
  assert public.wallet_notice_deadline('2026-12-12 01:45+07','20:00','02:00')='2026-12-12 20:15+07'::timestamptz;
  assert public.wallet_notice_deadline('2026-12-12 02:00+07',null,null)='2026-12-12 02:30+07'::timestamptz;
  insert into shops(shop_id,status,admin_group_id,membership_notice_recipient_uid,line_oa_token,line_notifications_enabled)
    values('SHOP_001','active',group_id,owner_id,'test token',true),
      ('SHOP_002','active',null,owner_id,'test token',true);
  insert into topup_requests(shop_id,status,type,member_id,created_at,amount,display_name)
    values('SHOP_001','Pending','ถอนเงิน','M0001',now()-interval '35 minutes',1250.50,'ต้น') returning id into wallet_id;
  insert into topup_requests(shop_id,status,type,member_id)
    values('SHOP_002','Pending','ฝากเงิน','M0002'),('SHOP_001','Approved','ฝากเงิน','M0003');
  assert (select count(*) from shop_staff_wallet_notices)=3;
  update topup_requests set uid='wallet-user' where id=wallet_id;
  insert into users values ('SHOP_001','wallet-user',null,null), ('SHOP_002','wallet-user','other-picture','other-name');
  insert into membership_applications values ('SHOP_001','wallet-user','correct-picture','ต้น');
  update topup_requests set display_name='' where id=wallet_id;
  create temporary table notice_test as select * from public.claim_shop_staff_wallet_notices();
  assert (select bool_and(amount=1250.50 and display_name='ต้น' and profile_pic='correct-picture' and requested_at is not null) from notice_test where request_id=wallet_id);
  assert (select count(*) from notice_test)=3;
  assert (select recipient from notice_test where request_id=wallet_id and kind='staff')=group_id;
  assert (select recipient from notice_test where request_id=wallet_id and kind='overdue')=owner_id;
  assert (select recipient from notice_test where shop_id='SHOP_002')=owner_id;
  assert not exists(select 1 from public.claim_shop_staff_wallet_notices());
  select retry_key into wallet_key from notice_test where request_id=wallet_id and kind='overdue';
  update shop_staff_wallet_notices set next_attempt_at=now(),sent_at=now() where kind='staff';
  update shop_staff_wallet_notices set next_attempt_at=now() where kind='overdue';
  assert (select retry_key from public.claim_shop_staff_wallet_notices())=wallet_key;
  update topup_requests set status='Approved' where id=wallet_id;
  update shop_staff_wallet_notices set next_attempt_at=now() where kind='overdue';
  assert not exists(select 1 from public.claim_shop_staff_wallet_notices());
  assert not has_function_privilege('anon','public.claim_shop_staff_wallet_notices()','execute');
end;
$test$;
