begin;
create table public.platform_branch_requests (
  id uuid primary key default gen_random_uuid(),
  source_shop_id text not null references public.shops(shop_id),
  owner_uid text not null,
  created_at timestamptz not null default now(),
  invite_id uuid unique references public.platform_shop_invites(invite_id)
);
create unique index platform_branch_pending_per_shop on public.platform_branch_requests(source_shop_id)
  where invite_id is null;

create table public.platform_pro_rewards (
  source_shop_id text primary key references public.shops(shop_id),
  target_shop_id text not null references public.shops(shop_id),
  kind text not null check (kind in ('branch','referral')),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  granted_by text not null,
  granted_at timestamptz not null default now()
);
alter table public.platform_branch_requests enable row level security;
alter table public.platform_pro_rewards enable row level security;
revoke all on public.platform_branch_requests,public.platform_pro_rewards from public,anon,authenticated;
grant select on public.platform_branch_requests,public.platform_pro_rewards to service_role;

-- Retire the old unrestricted branch links. Redeemed branches keep their data.
update public.platform_shop_invites set expires_at=least(expires_at,clock_timestamp())
  where own_branch and shop_id is null;

create function public.manage_platform_branch_request(p_shop text,p_actor text,p_approve boolean)
returns uuid language plpgsql security definer set search_path='' as $$
declare
  source_owner text;
  branch public.platform_branch_requests%rowtype;
  next_invite uuid;
begin
  perform 1 from public.shops where shop_id=p_shop and lower(status)='active' for update;
  if not found or p_shop='SHOP_000' then return null; end if;
  select uid into source_owner from public.users where shop_id=p_shop and member_id='M0000'
    and role in ('Admin','Superadmin') and status='Active';
  if not found or (not p_approve and source_owner<>p_actor) then return null; end if;
  select b.* into branch from public.platform_branch_requests b
      left join public.platform_shop_invites i on i.invite_id=b.invite_id
    where b.source_shop_id=p_shop and b.owner_uid=source_owner
      and (b.invite_id is null or (i.shop_id is null and i.expires_at>clock_timestamp()))
    order by b.created_at desc limit 1;
  if not found then
    if p_approve then return null; end if;
    insert into public.platform_branch_requests(source_shop_id,owner_uid)
      values(p_shop,source_owner) on conflict (source_shop_id) where invite_id is null do nothing;
    return (select id from public.platform_branch_requests where source_shop_id=p_shop and invite_id is null);
  end if;
  if not p_approve then return branch.id; end if;
  if branch.invite_id is not null then return branch.invite_id; end if;
  insert into public.platform_shop_invites(created_by,own_branch)
    values(source_owner,true) returning invite_id into next_invite;
  update public.platform_branch_requests set invite_id=next_invite where id=branch.id;
  return next_invite;
end $$;

create function public.grant_platform_pro_reward(p_source text,p_actor text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  invite public.platform_shop_invites%rowtype;
  kind text;
  target text;
  old_until timestamptz;
  start_at timestamptz;
  end_at timestamptz;
  reward public.platform_pro_rewards%rowtype;
begin
  select * into invite from public.platform_shop_invites where shop_id=p_source;
  if not found or p_source='SHOP_000' then return jsonb_build_object('code','REWARD_NOT_ELIGIBLE'); end if;
  if invite.own_branch and exists(select 1 from public.platform_branch_requests where invite_id=invite.invite_id) then
    kind := 'branch';
    target := p_source;
  elsif not invite.own_branch and invite.referrer_shop_id is not null and invite.referrer_shop_id<>'SHOP_000'
       and invite.redeemed_by is distinct from invite.created_by and not exists (
         select 1 from public.platform_shop_invites older where older.redeemed_by=invite.redeemed_by
           and older.shop_id is not null and substring(older.shop_id from '^SHOP_([0-9]+)$')::numeric<substring(p_source from '^SHOP_([0-9]+)$')::numeric
       ) then
    kind := 'referral';
    target := invite.referrer_shop_id;
  else return jsonb_build_object('code','REWARD_NOT_ELIGIBLE'); end if;

  -- Lock both shops in the same order for concurrent grants and purchases.
  perform 1 from public.shops where shop_id in (p_source,target) order by shop_id for update;
  select * into reward from public.platform_pro_rewards where source_shop_id=p_source;
  if found then return jsonb_build_object('code','OK','starts_at',reward.starts_at,'ends_at',reward.ends_at); end if;
  if not exists(select 1 from public.shops where shop_id=p_source and line_oa_bot_uid is not null
       and (kind='branch' or lower(status)='active')) then
    return jsonb_build_object('code','REWARD_SHOP_NOT_READY');
  end if;
  insert into public.platform_billing_state(shop_id) values(target) on conflict do nothing;
  select paid_until into old_until from public.platform_billing_state where shop_id=target for update;
  if kind='branch' and old_until>clock_timestamp() then return jsonb_build_object('code','REWARD_BRANCH_ALREADY_PAID'); end if;
  start_at := greatest(old_until,clock_timestamp());
  end_at := case when kind='branch' then start_at+interval '720 hours'
    else ((start_at at time zone 'Asia/Bangkok')+interval '1 month') at time zone 'Asia/Bangkok' end;
  insert into public.platform_billing_periods(shop_id,starts_at,ends_at,plan_code,remaining_slips)
    values(target,start_at,end_at,'pro',500);
  update public.platform_billing_state
    set plan_code=case when old_until=start_at then coalesce(plan_code,'pro') else 'pro' end,
        paid_until=end_at where shop_id=target;
  if kind='branch' then update public.shops set status='active' where shop_id=target; end if;
  insert into public.platform_pro_rewards(source_shop_id,target_shop_id,kind,starts_at,ends_at,granted_by)
    values(p_source,target,kind,start_at,end_at,p_actor);
  return jsonb_build_object('code','OK','starts_at',start_at,'ends_at',end_at);
end $$;
revoke all on function public.manage_platform_branch_request(text,text,boolean),public.grant_platform_pro_reward(text,text)
  from public,anon,authenticated;
grant execute on function public.manage_platform_branch_request(text,text,boolean),public.grant_platform_pro_reward(text,text) to service_role;
commit;
