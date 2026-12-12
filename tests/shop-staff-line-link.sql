-- Run in a disposable PostgreSQL database.
create role anon;
create role authenticated;
create role service_role;
create table public.shops(shop_id text primary key,status text);
create table public.users(shop_id text,uid text,role text,status text,member_id text,display_name text,primary key(shop_id,uid));
\ir ../supabase/migrations/20261213060000_shop_staff_line_link.sql
insert into public.shops values('SHOP_005','active'),('SHOP_006','active');
insert into users values('SHOP_005','original','Admin','Active','M0018','Member'),
 ('SHOP_005','customer','Customer','Active','M0019','Customer'),
 ('SHOP_006','other','Cashier','Active','M0002','Other');

do $test$
declare
  ticket uuid;
  second uuid;
begin
  ticket := (public.manage_shop_staff_line_link('SHOP_005','central','issue',null,'Account')->>'request_id')::uuid;
  assert public.manage_shop_staff_line_link('SHOP_006','other','accept',ticket,null)->>'code'='STAFF_LINK_INVALID';
  assert public.manage_shop_staff_line_link('SHOP_005','customer','accept',ticket,null)->>'code'='ADMIN_REQUIRED';
  assert public.manage_shop_staff_line_link('SHOP_005','original','preview',ticket,null)->>'member_id'='M0018';
  assert public.resolve_shop_staff_line('SHOP_005','central')='central';
  assert public.manage_shop_staff_line_link('SHOP_005','original','accept',ticket,null)->>'code'='OK';
  assert public.manage_shop_staff_line_link('SHOP_005','original','accept',ticket,null)->>'code'='STAFF_LINK_INVALID';
  assert public.resolve_shop_staff_line('SHOP_005','central')='original';
  assert public.resolve_shop_staff_line('SHOP_006','central')='central';
  second := (public.manage_shop_staff_line_link('SHOP_005','central2','issue',null,'Other')->>'request_id')::uuid;
  assert public.manage_shop_staff_line_link('SHOP_005','original','accept',second,null)->>'code'='STAFF_LINK_CONFLICT';
  update public.shop_staff_link_requests set expires_at=clock_timestamp()-interval '1 second' where id=second;
  assert public.manage_shop_staff_line_link('SHOP_005','original','accept',second,null)->>'code'='STAFF_LINK_INVALID';
  update public.users set status='Inactive' where uid='original';
  assert public.resolve_shop_staff_line('SHOP_005','central')='central';
  update public.users set status='Active',role='Customer' where uid='original';
  assert public.resolve_shop_staff_line('SHOP_005','central')='central';
  assert not has_function_privilege('anon','public.manage_shop_staff_line_link(text,text,text,uuid,text)','execute');
end;
$test$;
