create table public.shop_rich_menu_members(shop_id text,oa_uid text,applied_id text,lease uuid,refresh_after timestamptz default now(),primary key(shop_id,oa_uid));
create table public.shop_rich_menus(shop_id text,bot_uid text,published_id text);
create table public.shop_rich_menu_pilots(shop_id text,member_uid text);
create table public.shops(shop_id text,line_oa_bot_uid text,status text,line_oa_token text);
create view public.shop_oa_runtime as select * from public.shops;
create table public.shop_oa_member_links(shop_id text,bot_uid text,oa_uid text,member_uid text);
create table public.users(shop_id text,uid text,status text,role text);
create table public.membership_applications(shop_id text,line_uid text,state text);
create table public.shop_rich_menu_versions(shop_id text,menu_id text);
\ir ../supabase/migrations/20261213180000_rich_menu_active_members.sql

insert into shops values ('SHOP_005','oa-bot','active','token');
insert into shop_rich_menus values ('SHOP_005','oa-bot','member-menu');
insert into shop_rich_menu_pilots values ('SHOP_005',null);
insert into shop_oa_member_links values ('SHOP_005','oa-bot','oa-cashier','cashier'),('SHOP_005','oa-bot','oa-pending','pending');
insert into users values ('SHOP_005','cashier','Active','Cashier'),('SHOP_005','pending','Active','Customer');
insert into membership_applications values ('SHOP_005','cashier','Approved'),('SHOP_005','pending','Pending');

do $$
begin
  assert (select count(*) from public.claim_shop_rich_menu_sync() where oa_uid='oa-cashier' and menu_id='member-menu')=1;
  assert not exists(select from shop_rich_menu_members where oa_uid='oa-pending');
  update shop_rich_menu_members set applied_id='member-menu',lease=null;
  update users set role='Customer' where uid='cashier';
  update users set status='Inactive' where uid='cashier';
  assert (select count(*) from public.claim_shop_rich_menu_sync() where oa_uid='oa-cashier' and menu_id is null)=1;
  update shop_rich_menu_members set applied_id=null,lease=null,refresh_after=now()+interval '1 day';
  update users set status='Active',role='Cashier' where uid='cashier';
  assert (select count(*) from public.claim_shop_rich_menu_sync() where oa_uid='oa-cashier' and menu_id='member-menu')=1;
end $$;
