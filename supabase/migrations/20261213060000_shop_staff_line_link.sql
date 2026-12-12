begin;
create table public.shop_staff_line_links (
  shop_id text not null references public.shops(shop_id) on delete cascade,
  admin_line_uid text not null,
  member_uid text not null,
  linked_at timestamptz not null default now(),
  primary key(shop_id,admin_line_uid),
  unique(shop_id,member_uid),
  foreign key(shop_id,member_uid) references public.users(shop_id,uid) on delete cascade
);
create table public.shop_staff_link_requests (
  id uuid primary key default gen_random_uuid(),
  shop_id text not null references public.shops(shop_id) on delete cascade,
  admin_line_uid text not null,
  admin_name text not null,
  expires_at timestamptz not null default now()+interval '10 minutes',
  accepted_at timestamptz
);
alter table public.shop_staff_line_links enable row level security;
alter table public.shop_staff_link_requests enable row level security;
revoke all on public.shop_staff_line_links,public.shop_staff_link_requests from public,anon,authenticated;

create function public.resolve_shop_staff_line(p_shop text,p_admin_uid text)
returns text language sql stable security definer set search_path='' as $$
  select coalesce((select u.uid
    from public.shop_staff_line_links l join public.users u on u.shop_id=l.shop_id and u.uid=l.member_uid
    where l.shop_id=p_shop and l.admin_line_uid=p_admin_uid
      and not exists (select 1 from public.users direct where direct.shop_id=p_shop and direct.uid=p_admin_uid
        and direct.status='Active' and direct.role in ('Admin','Superadmin','Cashier','Operator','MC'))
      and u.status='Active' and u.role in ('Admin','Superadmin','Cashier','Operator','MC')),p_admin_uid)
$$;

create function public.manage_shop_staff_line_link(p_shop text,p_actor text,p_action text,p_request uuid,p_admin_name text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  request public.shop_staff_link_requests%rowtype;
  member public.users%rowtype;
begin
  if not exists(select 1 from public.shops where shop_id=p_shop and lower(status)='active') then
    return jsonb_build_object('code','SHOP_NOT_AVAILABLE');
  end if;
  if p_action='issue' then
    insert into public.shop_staff_link_requests(shop_id,admin_line_uid,admin_name)
      values(p_shop,p_actor,left(coalesce(nullif(p_admin_name,''),'บัญชี LINE'),100)) returning * into request;
    return jsonb_build_object('code','OK','request_id',request.id);
  end if;
  if p_action not in ('preview','accept') then return jsonb_build_object('code','STAFF_LINK_INVALID'); end if;
  select * into request from public.shop_staff_link_requests
    where id=p_request and shop_id=p_shop and expires_at>clock_timestamp() and accepted_at is null for update;
  if not found then return jsonb_build_object('code','STAFF_LINK_INVALID'); end if;
  select * into member from public.users where shop_id=p_shop and uid=p_actor
    and status='Active' and role in ('Admin','Superadmin','Cashier','Operator','MC') for no key update;
  if not found then return jsonb_build_object('code','ADMIN_REQUIRED'); end if;
  if p_action='preview' then
    return jsonb_build_object('code','OK','member_id',member.member_id,'name',member.display_name,
      'admin_name',request.admin_name,'role',member.role);
  end if;
  if request.admin_line_uid<>p_actor and exists (
    select 1 from public.users where shop_id=p_shop and uid=request.admin_line_uid
      and status='Active' and role in ('Admin','Superadmin','Cashier','Operator','MC')
  ) then return jsonb_build_object('code','STAFF_LINK_CONFLICT'); end if;
  insert into public.shop_staff_line_links(shop_id,admin_line_uid,member_uid)
    values(p_shop,request.admin_line_uid,p_actor) on conflict do nothing;
  if not exists (select 1 from public.shop_staff_line_links
    where shop_id=p_shop and admin_line_uid=request.admin_line_uid and member_uid=p_actor) then
    return jsonb_build_object('code','STAFF_LINK_CONFLICT');
  end if;
  update public.shop_staff_link_requests set accepted_at=clock_timestamp() where id=request.id;
  return jsonb_build_object('code','OK');
end $$;
revoke all on function public.resolve_shop_staff_line(text,text),
  public.manage_shop_staff_line_link(text,text,text,uuid,text) from public,anon,authenticated;
grant execute on function public.resolve_shop_staff_line(text,text),
  public.manage_shop_staff_line_link(text,text,text,uuid,text) to service_role;
commit;
