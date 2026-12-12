begin;

create table shop_finance_private.promoter_signup_invites (
  id uuid primary key default gen_random_uuid(),
  shop_id text not null,
  leader_uid text not null,
  base_rate numeric not null,
  tiers jsonb not null,
  expires_at timestamptz not null default (clock_timestamp()+interval '24 hours'),
  accepted_by text,
  accepted_at timestamptz
);
revoke all on shop_finance_private.promoter_signup_invites from public,anon,authenticated,service_role;

create function public.manage_promoter_signup_invite(
  p_shop text,p_uid text,p_action text,p_native boolean,p_id uuid,p_base numeric,p_tiers jsonb,
  p_name text,p_picture text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  shop public.shops%rowtype;
  invite shop_finance_private.promoter_signup_invites%rowtype;
  leader public.users%rowtype;
  shop_rate numeric;
  tier jsonb;
  last_threshold numeric := 0;
  last_extra numeric := 0;
  threshold numeric;
  extra numeric;
  name text := coalesce(nullif(left(btrim(p_name),80),''),'สมาชิก LINE');
begin
  if p_uid !~ '^U[0-9a-fA-F]{32}$' or p_uid is null
    or p_action not in ('issue','preview','accept') then return jsonb_build_object('code','TEAM_INVITE_INVALID'); end if;
  -- Serialize accepting a new identity with signup in the shop LIFF, and
  -- team changes with the team-management RPC.
  select * into shop from public.shops where shop_id=p_shop and lower(status)='active' for update;
  if not found then return jsonb_build_object('code','SHOP_NOT_AVAILABLE'); end if;
  if p_action='issue' then
    invite.leader_uid := p_uid;
    invite.base_rate := p_base;
    invite.tiers := p_tiers;
  else
    select * into invite from shop_finance_private.promoter_signup_invites
      where id=p_id and shop_id=p_shop for update;
    if not found then return jsonb_build_object('code','TEAM_INVITE_INVALID'); end if;
    if invite.accepted_by is not null then
      if invite.accepted_by=p_uid and exists (
        select 1 from public.users where shop_id=p_shop and uid=p_uid and role='Promoter' and status='Active'
      ) then return jsonb_build_object('code','OK','accepted',true); end if;
      return jsonb_build_object('code','TEAM_INVITE_USED');
    end if;
    if invite.expires_at<=clock_timestamp() then return jsonb_build_object('code','TEAM_INVITE_EXPIRED'); end if;
    if exists (select 1 from public.users where shop_id=p_shop and uid=p_uid)
      or exists (select 1 from public.membership_applications where shop_id=p_shop and line_uid=p_uid)
      or public.resolve_shop_oa_member(p_shop,p_uid) is not null
    then return jsonb_build_object('code','TEAM_INVITE_EXISTING_MEMBER'); end if;

    -- A shop with native signups must use its own LIFF for new invites.
    -- Turning that LIFF off does not make its members new on the central LIFF.
    if not p_native and exists (
      select 1 from public.shop_oa_member_links l where l.shop_id=p_shop and l.member_uid=l.oa_uid
    ) then return jsonb_build_object('code','SHOP_LIFF_REQUIRED'); end if;

    if p_native then
      if shop.line_oa_bot_uid is null then return jsonb_build_object('code','SHOP_OA_NOT_CONFIGURED'); end if;
      -- Same rule as the ordinary shop-LIFF signup. An unmapped legacy UID
      -- could be another Provider's UID for this LINE account.
      if exists (
        select 1 from (
          select uid from public.users where shop_id=p_shop
          union
          select line_uid from public.membership_applications where shop_id=p_shop
        ) existing where public.resolve_shop_oa_recipient(p_shop,existing.uid) is null
      ) then return jsonb_build_object('code','LEGACY_MEMBERS_NOT_LINKED'); end if;
    end if;
  end if;

  select * into leader from public.users where shop_id=p_shop and uid=invite.leader_uid
    and role='Promoter' and status='Active' for share;
  if not found or exists (select 1 from shop_finance_private.current_promoter_team_assignments
    where shop_id=p_shop and promoter_uid=invite.leader_uid and leader_uid is not null)
    then return jsonb_build_object('code','TEAM_LEADER_REQUIRED'); end if;

  select coalesce((select comm_rate from public.system_settings where shop_id=p_shop),0.01) into shop_rate;
  if invite.base_rate is null or invite.base_rate not between 0 and shop_rate
    or invite.base_rate<>round(invite.base_rate,4)
    or jsonb_typeof(invite.tiers) is distinct from 'array'
    then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
  if jsonb_array_length(invite.tiers)>3 then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
  for tier in select value from jsonb_array_elements(invite.tiers) loop
    if jsonb_typeof(tier->'threshold') is distinct from 'number'
      or jsonb_typeof(tier->'extra_rate') is distinct from 'number'
      then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
    threshold := (tier->>'threshold')::numeric;
    extra := (tier->>'extra_rate')::numeric;
    if threshold<=last_threshold or threshold>999999999 or threshold<>round(threshold,2)
      or extra<=last_extra or extra<>round(extra,4) or invite.base_rate+extra>shop_rate
      then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
    last_threshold := threshold;
    last_extra := extra;
  end loop;

  if p_action='issue' then
    insert into shop_finance_private.promoter_signup_invites(shop_id,leader_uid,base_rate,tiers)
      values(p_shop,p_uid,p_base,p_tiers) returning * into invite;
    return jsonb_build_object('code','OK','invite_id',invite.id,'expires_at',invite.expires_at);
  elsif p_action='preview' then
    return jsonb_build_object('code','OK','leader_name',coalesce(leader.display_name,leader.member_id),
      'shop_name',shop.shop_name,'base_rate',invite.base_rate,'tiers',invite.tiers);
  end if;

  insert into public.membership_applications(shop_id,line_uid,display_name,profile_pic,state,referral_member_id)
    values(p_shop,p_uid,name,p_picture,'Approved',leader.member_id)
    on conflict (shop_id,line_uid) do nothing;
  if not found then return jsonb_build_object('code','TEAM_INVITE_EXISTING_MEMBER'); end if;

  -- The approved-member trigger creates the canonical profile. Change its role
  -- within the same transaction so a player account is never committed.
  update public.users set role='Promoter'
    where shop_id=p_shop and uid=p_uid and status='Active' and role='Customer';
  if not found then raise exception 'TEAM_PROMOTER_PROFILE_NOT_CREATED'; end if;
  if p_native then
    insert into public.shop_oa_member_links(shop_id,member_uid,bot_uid,oa_uid)
      values(p_shop,p_uid,shop.line_oa_bot_uid,p_uid);
  end if;
  insert into shop_finance_private.promoter_team_assignments values
    (p_shop,p_uid,clock_timestamp(),invite.leader_uid,invite.base_rate);
  insert into shop_finance_private.promoter_team_targets values
    (p_shop,invite.leader_uid,p_uid,shop_finance_private.promoter_month(clock_timestamp()),invite.tiers);
  update shop_finance_private.promoter_signup_invites set accepted_by=p_uid,accepted_at=clock_timestamp()
    where id=invite.id;
  return jsonb_build_object('code','OK','accepted',true);
end;
$$;
revoke all on function public.manage_promoter_signup_invite(text,text,text,boolean,uuid,numeric,jsonb,text,text)
  from public,anon,authenticated;
grant execute on function public.manage_promoter_signup_invite(text,text,text,boolean,uuid,numeric,jsonb,text,text)
  to service_role;

commit;
