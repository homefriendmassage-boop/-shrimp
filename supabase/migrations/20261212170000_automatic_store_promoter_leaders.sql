begin;

alter table public.users add column promoter_team_only boolean not null default false;
update public.users u set promoter_team_only=true where exists (
  select 1 from shop_finance_private.promoter_team_assignments a
  where a.shop_id=u.shop_id and a.promoter_uid=u.uid and a.leader_uid is not null
);

create function shop_finance_private.is_store_promoter(p_shop text,p_uid text)
returns boolean language sql stable set search_path='' as $$
  select exists (select 1 from public.users
    where shop_id=p_shop and uid=p_uid and role='Promoter' and status='Active' and not promoter_team_only)
$$;
revoke all on function shop_finance_private.is_store_promoter(text,text) from public,anon,authenticated,service_role;

-- An explicit Admin role change may make a former, detached team member an
-- independent Promoter. Existing teams must be detached first.
create function shop_finance_private.guard_store_promoter_assignment()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.role='Promoter' and not new.promoter_team_only and exists (
    select 1 from shop_finance_private.current_promoter_team_assignments
    where shop_id=new.shop_id and promoter_uid=new.uid and leader_uid is not null
  ) then raise exception 'TEAM_PROMOTER_STILL_ASSIGNED'; end if;
  return new;
end
$$;
revoke all on function shop_finance_private.guard_store_promoter_assignment() from public,anon,authenticated,service_role;
create trigger guard_store_promoter_assignment before update of role,promoter_team_only on public.users
  for each row execute function shop_finance_private.guard_store_promoter_assignment();

create or replace function public.manage_promoter_team(
  p_shop text,p_actor text,p_action text,p_member text,p_leader text,p_base numeric,p_tiers jsonb,p_month date,p_admin boolean
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  actor_role text;
  member_uid text;
  target_leader text;
  prior_leader text;
  prior_base numeric;
  actor_can_manage boolean;
  member_role text;
  member_team_only boolean;
  is_admin boolean;
  shop_rate numeric;
  month_now date := shop_finance_private.promoter_month(clock_timestamp());
  next_month date := (month_now+interval '1 month')::date;
  selected_month date;
  prior_threshold numeric := 0;
  prior_extra numeric := 0;
  threshold numeric;
  extra numeric;
  tier jsonb;
  target_month date;
  invitation shop_finance_private.promoter_team_requests%rowtype;
  terms_base numeric := p_base;
  terms_tiers jsonb := p_tiers;
  approving boolean := p_action='approve';
begin
  -- Shares the shop lock with round settlement. Changes cannot race an
  -- independent transfer or change the tier schedule halfway through a round.
  if p_action='read' then
    perform 1 from public.shops where shop_id=p_shop and lower(status)='active';
  else
    perform 1 from public.shops where shop_id=p_shop and lower(status)='active' for update;
  end if;
  if not found then return jsonb_build_object('code','SHOP_NOT_AVAILABLE'); end if;
  select role into actor_role from public.users where shop_id=p_shop and uid=p_actor and status='Active';
  is_admin := coalesce(actor_role in ('Admin','Superadmin'),false);
  if (p_admin is true and not is_admin) or (p_admin is not true and actor_role is distinct from 'Promoter') then return jsonb_build_object('code','TEAM_ACCESS_REQUIRED'); end if;
  actor_can_manage := shop_finance_private.is_store_promoter(p_shop,p_actor);
  select comm_rate into shop_rate from public.system_settings where shop_id=p_shop;
  shop_rate := coalesce(shop_rate,0.01);
  selected_month := coalesce(p_month,month_now);

  if p_action='read' then
    return jsonb_build_object('code','OK','is_admin',is_admin,'can_manage',actor_can_manage,
      'automatic_store_leaders',true,
      'month',selected_month,'current_month',month_now,'next_month',next_month,'shop_rate',shop_rate,
      'own_member_id',(select member_id from public.users where shop_id=p_shop and uid=p_actor),
      'own_leader_id',(select l.member_id from shop_finance_private.current_promoter_team_assignments a
        join public.users l on l.shop_id=a.shop_id and l.uid=a.leader_uid
        where a.shop_id=p_shop and a.promoter_uid=p_actor),
      'requests',coalesce((
        select jsonb_agg(jsonb_build_object('id',r.id,'state',r.state,'member_id',u.member_id,
          'name',u.display_name,'leader_id',l.member_id,'leader_name',l.display_name,'base_rate',r.base_rate,
          'tiers',r.tiers,'recipient',r.promoter_uid=p_actor,'requested_at',r.requested_at,
          'previous_leader_id',source.member_id,
          'eligible',u.status='Active' and (
            (u.role='Customer' and r.previous_leader_uid is null)
            or (u.role='Promoter' and u.promoter_team_only and r.previous_leader_uid is not null
              and current_team.leader_uid=r.previous_leader_uid)
          ),
          'signup_referrer_id',case when is_admin then signup.referrer_id end)
          order by r.requested_at desc,r.id)
        from shop_finance_private.promoter_team_requests r
        join public.users u on u.shop_id=r.shop_id and u.uid=r.promoter_uid
        join public.users l on l.shop_id=r.shop_id and l.uid=r.leader_uid
        left join public.users source on source.shop_id=r.shop_id and source.uid=r.previous_leader_uid
        left join shop_finance_private.current_promoter_team_assignments current_team
          on current_team.shop_id=r.shop_id and current_team.promoter_uid=r.promoter_uid
        left join lateral (
          select a.referral_member_id as referrer_id from public.membership_applications a
          where a.shop_id=r.shop_id and a.line_uid=r.promoter_uid order by a.requested_at desc limit 1
        ) signup on is_admin
        where r.shop_id=p_shop and r.state in ('AwaitingConsent','AwaitingApproval')
          and (is_admin or p_actor in (r.promoter_uid,r.leader_uid,r.previous_leader_uid))
      ),'[]'::jsonb),
      'leaders',case when is_admin or actor_can_manage then coalesce((
        select jsonb_agg(jsonb_build_object('member_id',u.member_id,'name',u.display_name) order by u.member_id)
        from public.users u
        where u.shop_id=p_shop and u.role='Promoter' and u.status='Active' and not u.promoter_team_only
      ),'[]'::jsonb) else '[]'::jsonb end,
      'rows',coalesce((
        with latest as (
          select * from shop_finance_private.current_promoter_team_assignments where shop_id=p_shop
        ), team_pairs as (
          select a.promoter_uid,a.leader_uid from latest a where a.leader_uid is not null
          union
          select m.promoter_uid,m.leader_uid from shop_finance_private.promoter_team_months m
          where m.shop_id=p_shop and m.month=selected_month
        )
        select jsonb_agg(jsonb_build_object(
          'member_id',u.member_id,'name',u.display_name,'leader_id',l.member_id,'leader_name',l.display_name,
          'current',coalesce(a.leader_uid=q.leader_uid,false),
          'base_rate',case when a.leader_uid=q.leader_uid then a.base_rate end,
          'tiers',coalesce(t.tiers,'[]'::jsonb),
          'pending_tiers',pending.tiers,
          'stake',coalesce(m.stake,0),'base_amount',coalesce(m.base_amount,0),
          'bonus_amount',coalesce(m.bonus_amount,0),
          'leader_amount',case when is_admin or q.leader_uid=p_actor then coalesce(m.leader_amount,0) end
        ) order by l.member_id,u.member_id)
        from team_pairs q join public.users u on u.shop_id=p_shop and u.uid=q.promoter_uid
        join public.users l on l.shop_id=p_shop and l.uid=q.leader_uid
        left join latest a on a.promoter_uid=q.promoter_uid
        left join shop_finance_private.promoter_team_months m on m.shop_id=p_shop and m.month=selected_month
          and m.leader_uid=q.leader_uid and m.promoter_uid=q.promoter_uid
        left join lateral (
          select tiers from shop_finance_private.promoter_team_targets
          where shop_id=p_shop and leader_uid=q.leader_uid and promoter_uid=q.promoter_uid
            and effective_month<=selected_month order by effective_month desc limit 1
        ) t on true
        left join shop_finance_private.promoter_team_targets pending on pending.shop_id=p_shop
          and pending.leader_uid=q.leader_uid and pending.promoter_uid=q.promoter_uid
          and pending.effective_month=next_month and selected_month=month_now
        where is_admin or q.leader_uid=p_actor or q.promoter_uid=p_actor
      ),'[]'::jsonb));
  end if;

  if p_action in ('consent','decline','approve','reject') then
    if p_member is null or p_member !~ '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$' then
      return jsonb_build_object('code','TEAM_REQUEST_INVALID');
    end if;
    select * into invitation from shop_finance_private.promoter_team_requests
      where shop_id=p_shop and id=p_member::uuid for update;
    if not found or (p_action in ('approve','reject') and not is_admin)
      or (p_action in ('consent','decline') and (is_admin or invitation.promoter_uid<>p_actor))
    then return jsonb_build_object('code','TEAM_REQUEST_INVALID'); end if;

    if p_action='consent' and invitation.state='AwaitingConsent' then
      if invitation.previous_leader_uid is null or not exists (
        select 1 from public.users u join shop_finance_private.current_promoter_team_assignments a
          on a.shop_id=u.shop_id and a.promoter_uid=u.uid
        where u.shop_id=p_shop and u.uid=p_actor and u.role='Promoter' and u.status='Active'
          and u.promoter_team_only and a.leader_uid=invitation.previous_leader_uid
      ) then return jsonb_build_object('code','TEAM_REQUEST_STALE'); end if;
      update shop_finance_private.promoter_team_requests set state='AwaitingApproval',consented_at=clock_timestamp()
        where id=invitation.id;
      return jsonb_build_object('code','OK','state','AwaitingApproval');
    elsif (p_action='decline' and invitation.state='AwaitingConsent')
       or (p_action='reject' and invitation.state in ('AwaitingConsent','AwaitingApproval')) then
      update shop_finance_private.promoter_team_requests set state='Rejected', decided_at=clock_timestamp(),decided_by=p_actor
        where id=invitation.id;
      return jsonb_build_object('code','OK','state','Rejected');
    elsif not approving or invitation.state<>'AwaitingApproval' or invitation.consented_at is null then
      return jsonb_build_object('code','TEAM_CONSENT_REQUIRED');
    end if;
    member_uid := invitation.promoter_uid;
    target_leader := invitation.leader_uid;
    terms_base := invitation.base_rate;
    terms_tiers := invitation.tiers;
    select u.role,u.promoter_team_only into member_role,member_team_only from public.users u where u.shop_id=p_shop and u.uid=member_uid
      and u.status='Active' and (u.role='Promoter' or (u.role='Customer' and exists (
        select 1 from public.membership_applications a where a.shop_id=u.shop_id and a.line_uid=u.uid
          and a.member_id=u.member_id and a.state='Approved'
      ))) for update of u;
    if not found then return jsonb_build_object('code','TEAM_PROMOTER_REQUIRED'); end if;
    if member_role='Promoter' and (not member_team_only or invitation.previous_leader_uid is null)
      then return jsonb_build_object('code','TEAM_PROMOTER_CANNOT_JOIN'); end if;
    if member_role='Customer' and invitation.previous_leader_uid is not null
      then return jsonb_build_object('code','TEAM_REQUEST_STALE'); end if;
  else
    select uid,promoter_team_only into member_uid,member_team_only from public.users
      where shop_id=p_shop and member_id=p_member
        and (p_action='remove' or (role='Promoter' and status='Active'));
    if not found then return jsonb_build_object('code','TEAM_PROMOTER_REQUIRED'); end if;
  end if;

  select leader_uid,base_rate into prior_leader,prior_base from shop_finance_private.current_promoter_team_assignments
    where shop_id=p_shop and promoter_uid=member_uid;
  if approving and prior_leader is distinct from invitation.previous_leader_uid
    then return jsonb_build_object('code','TEAM_REQUEST_STALE'); end if;

  if p_action not in ('assign','remove','approve','transfer') then return jsonb_build_object('code','TEAM_ACCESS_REQUIRED'); end if;
  if not is_admin and not actor_can_manage then return jsonb_build_object('code','TEAM_LEADER_REQUIRED'); end if;
  if not is_admin and prior_leader is not null and prior_leader<>p_actor then
    return jsonb_build_object('code','TEAM_ADMIN_TRANSFER_REQUIRED');
  end if;
  if p_action='remove' then
    if prior_leader is not null then
      insert into shop_finance_private.promoter_team_assignments values(p_shop,member_uid,clock_timestamp(),null,0);
    end if;
    return jsonb_build_object('code','OK');
  end if;

  if not approving and (is_admin or p_action='transfer') then
    select uid into target_leader from public.users where shop_id=p_shop and member_id=p_leader
      and role='Promoter' and status='Active';
  elsif not approving then
    target_leader := p_actor;
  end if;
  perform 1 from public.users where shop_id=p_shop and uid=target_leader
    and status='Active' and role='Promoter' for share;
  if not found or not shop_finance_private.is_store_promoter(p_shop,target_leader)
    then return jsonb_build_object('code','TEAM_LEADER_REQUIRED'); end if;
  if member_uid=target_leader or exists (
    select 1 from shop_finance_private.current_promoter_team_assignments
    where shop_id=p_shop and leader_uid=member_uid
  ) then return jsonb_build_object('code','TEAM_SINGLE_LEVEL'); end if;

  if p_action='transfer' then
    if prior_leader is null or not member_team_only then
      return jsonb_build_object('code','TEAM_PROMOTER_CANNOT_JOIN');
    end if;
    if target_leader=prior_leader then return jsonb_build_object('code','TEAM_TRANSFER_SAME_LEADER'); end if;
    terms_base := prior_base;
    select coalesce((
      select t.tiers from shop_finance_private.promoter_team_targets t
      where t.shop_id=p_shop and t.promoter_uid=member_uid and t.leader_uid in (target_leader,prior_leader)
        and t.effective_month<=month_now
      order by (t.leader_uid=target_leader) desc,t.effective_month desc limit 1
    ),'[]'::jsonb) into terms_tiers;
  end if;

  if terms_base is null or terms_base not between 0 and shop_rate or terms_base<>round(terms_base,4)
    or jsonb_typeof(terms_tiers) is distinct from 'array' then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
  if jsonb_array_length(terms_tiers)>3 then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
  for tier in select value from jsonb_array_elements(terms_tiers) loop
    if jsonb_typeof(tier->'threshold') is distinct from 'number'
      or jsonb_typeof(tier->'extra_rate') is distinct from 'number' then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
    threshold := (tier->>'threshold')::numeric;
    extra := (tier->>'extra_rate')::numeric;
    if threshold<=prior_threshold or threshold>999999999 or threshold<>round(threshold,2)
      or extra<=prior_extra or extra<>round(extra,4) or terms_base+extra>shop_rate
    then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
    prior_threshold := threshold;
    prior_extra := extra;
  end loop;

  if p_action='transfer' then
    insert into shop_finance_private.promoter_team_requests
      (shop_id,promoter_uid,leader_uid,previous_leader_uid,base_rate,tiers,requested_by)
    values(p_shop,member_uid,target_leader,prior_leader,terms_base,terms_tiers,p_actor)
    on conflict (shop_id,promoter_uid) where state in ('AwaitingConsent','AwaitingApproval') do nothing;
    if not found then return jsonb_build_object('code','TEAM_REQUEST_EXISTS'); end if;
    return jsonb_build_object('code','OK','state','AwaitingConsent');
  end if;

  -- Rate changes are allowed only inside an existing team. New team
  -- membership starts with the QR invitation and a Customer identity.
  if not approving and prior_leader is distinct from target_leader then
    return jsonb_build_object('code','TEAM_PROMOTER_CANNOT_JOIN');
  end if;
  if approving then
    update public.users set role='Promoter',promoter_team_only=true
      where shop_id=p_shop and uid=member_uid;
  end if;

  if prior_leader is distinct from target_leader or prior_base is distinct from terms_base then
    insert into shop_finance_private.promoter_team_assignments
      values(p_shop,member_uid,clock_timestamp(),target_leader,terms_base);
  end if;

  target_month := case when exists (select 1 from shop_finance_private.promoter_team_targets
    where shop_id=p_shop and leader_uid=target_leader and promoter_uid=member_uid)
    then next_month else month_now end;
  if terms_tiers is distinct from (select tiers from shop_finance_private.promoter_team_targets
    where shop_id=p_shop and leader_uid=target_leader and promoter_uid=member_uid and effective_month<next_month
    order by effective_month desc limit 1) then
    insert into shop_finance_private.promoter_team_targets values(p_shop,target_leader,member_uid,target_month,terms_tiers)
      on conflict (shop_id,leader_uid,promoter_uid,effective_month) do update set tiers=excluded.tiers;
  elsif not approving then
    delete from shop_finance_private.promoter_team_targets
    where shop_id=p_shop and leader_uid=target_leader and promoter_uid=member_uid and effective_month=next_month;
  end if;
  if approving then
    update shop_finance_private.promoter_team_requests
      set state='Approved',decided_at=clock_timestamp(),decided_by=p_actor where id=invitation.id;
    return jsonb_build_object('code','OK','state','Approved');
  end if;
  return jsonb_build_object('code','OK');
end;
$$;

create or replace function public.manage_promoter_signup_invite(
  p_shop text,p_uid text,p_action text,p_native boolean,p_id uuid,p_base numeric,p_tiers jsonb,
  p_name text,p_picture text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  shop public.shops%rowtype;
  invite shop_finance_private.promoter_signup_invites%rowtype;
  leader public.users%rowtype;
  recipient public.users%rowtype;
  recipient_uid text := p_uid;
  request_id uuid;
  request_state text;
  existing_member boolean := false;
  prior_leader text;
  shop_rate numeric;
  tier jsonb;
  last_threshold numeric := 0;
  last_extra numeric := 0;
  threshold numeric;
  extra numeric;
  name text := coalesce(nullif(left(btrim(p_name),80),''),'สมาชิก LINE');
begin
  if p_uid !~ '^U[0-9a-fA-F]{32}$' or p_uid is null
    or p_action not in ('issue','preview','accept','accept_existing') then return jsonb_build_object('code','TEAM_INVITE_INVALID'); end if;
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
    if p_native then
      recipient_uid := coalesce(public.resolve_shop_oa_member(p_shop,p_uid),p_uid);
    end if;
    if invite.accepted_by is not null then
      if invite.accepted_by=recipient_uid then
        if invite.team_request_id is not null then
          select state into request_state from shop_finance_private.promoter_team_requests
            where shop_id=p_shop and id=invite.team_request_id;
          return jsonb_build_object('code','OK','request_state',request_state,
            'accepted',request_state='Approved' and exists (
              select 1 from public.users where shop_id=p_shop and uid=recipient_uid and role='Promoter' and status='Active'
            ));
        end if;
        if exists (select 1 from public.users where shop_id=p_shop and uid=recipient_uid and role='Promoter' and status='Active')
          then return jsonb_build_object('code','OK','accepted',true); end if;
      end if;
      return jsonb_build_object('code','TEAM_INVITE_USED');
    end if;
    if invite.expires_at<=clock_timestamp() then return jsonb_build_object('code','TEAM_INVITE_EXPIRED'); end if;
    select * into recipient from public.users where shop_id=p_shop and uid=recipient_uid for share;
    existing_member := found;
    if existing_member then
      if recipient.role='Promoter' then return jsonb_build_object('code','TEAM_PROMOTER_CANNOT_JOIN'); end if;
      if recipient.status is distinct from 'Active' or recipient.role is distinct from 'Customer'
        or (recipient.role='Customer' and not exists (
          select 1 from public.membership_applications where shop_id=p_shop and line_uid=recipient_uid
            and member_id=recipient.member_id and state='Approved'
        )) then return jsonb_build_object('code','TEAM_INVITE_EXISTING_MEMBER'); end if;
      select leader_uid into prior_leader from shop_finance_private.current_promoter_team_assignments
        where shop_id=p_shop and promoter_uid=recipient_uid;
      if recipient_uid=invite.leader_uid or exists (
        select 1 from shop_finance_private.current_promoter_team_assignments where shop_id=p_shop and leader_uid=recipient_uid
      ) then return jsonb_build_object('code','TEAM_SINGLE_LEVEL'); end if;
      if prior_leader=invite.leader_uid then return jsonb_build_object('code','TEAM_INVITE_ALREADY_ON_TEAM'); end if;
      if prior_leader is not null then return jsonb_build_object('code','TEAM_PROMOTER_STILL_ASSIGNED'); end if;
    elsif exists (select 1 from public.membership_applications where shop_id=p_shop and line_uid=recipient_uid)
      or recipient_uid<>p_uid
    then return jsonb_build_object('code','TEAM_INVITE_EXISTING_MEMBER'); end if;

    if p_action='accept_existing' and not existing_member then
      return jsonb_build_object('code','LINE_FRIEND_REQUIRED');
    end if;

    -- A shop with native signups must use its own LIFF for new invites.
    -- Turning that LIFF off does not make its members new on the central LIFF.
    if not existing_member and not p_native and exists (
      select 1 from public.shop_oa_member_links l where l.shop_id=p_shop and l.member_uid=l.oa_uid
    ) then return jsonb_build_object('code','SHOP_LIFF_REQUIRED'); end if;

    if not existing_member and p_native then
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
  if not found or not shop_finance_private.is_store_promoter(p_shop,invite.leader_uid)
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
      'shop_name',shop.shop_name,'base_rate',invite.base_rate,'tiers',invite.tiers,
      'requires_approval',existing_member);
  end if;

  if existing_member then
    insert into shop_finance_private.promoter_team_requests
      (shop_id,promoter_uid,leader_uid,previous_leader_uid,base_rate,tiers,requested_by,state,consented_at)
      values(p_shop,recipient_uid,invite.leader_uid,prior_leader,invite.base_rate,invite.tiers,invite.leader_uid,
        'AwaitingApproval',clock_timestamp())
      on conflict (shop_id,promoter_uid) where state in ('AwaitingConsent','AwaitingApproval') do nothing
      returning id into request_id;
    if not found then return jsonb_build_object('code','TEAM_REQUEST_EXISTS'); end if;
    update shop_finance_private.promoter_signup_invites
      set accepted_by=recipient_uid,accepted_at=clock_timestamp(),team_request_id=request_id where id=invite.id;
    return jsonb_build_object('code','OK','request_state','AwaitingApproval');
  end if;

  insert into public.membership_applications(shop_id,line_uid,display_name,profile_pic,state,referral_member_id)
    values(p_shop,p_uid,name,p_picture,'Approved',leader.member_id)
    on conflict (shop_id,line_uid) do nothing;
  if not found then return jsonb_build_object('code','TEAM_INVITE_EXISTING_MEMBER'); end if;

  -- The approved-member trigger creates the canonical profile. Change its role
  -- within the same transaction so a player account is never committed.
  update public.users set role='Promoter',promoter_team_only=true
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

commit;
