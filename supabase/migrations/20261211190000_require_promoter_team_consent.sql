begin;

create table shop_finance_private.promoter_team_requests (
  id uuid primary key default gen_random_uuid(),
  shop_id text not null,
  promoter_uid text not null,
  leader_uid text not null,
  previous_leader_uid text,
  base_rate numeric not null,
  tiers jsonb not null,
  requested_by text not null,
  requested_at timestamptz not null default clock_timestamp(),
  state text not null default 'AwaitingConsent'
    check (state in ('AwaitingConsent','AwaitingApproval','Approved','Rejected')),
  consented_at timestamptz,
  decided_by text,
  decided_at timestamptz
);
create unique index promoter_team_one_pending_request
  on shop_finance_private.promoter_team_requests(shop_id,promoter_uid)
  where state in ('AwaitingConsent','AwaitingApproval');
revoke all on shop_finance_private.promoter_team_requests from public,anon,authenticated,service_role;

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
  actor_can_manage := actor_role='Promoter' and not exists (
    select 1 from shop_finance_private.current_promoter_team_assignments
    where shop_id=p_shop and promoter_uid=p_actor and leader_uid is not null
  );
  select comm_rate into shop_rate from public.system_settings where shop_id=p_shop;
  shop_rate := coalesce(shop_rate,0.01);
  selected_month := coalesce(p_month,month_now);

  if p_action='read' then
    return jsonb_build_object('code','OK','is_admin',is_admin,'can_manage',actor_can_manage,
      'month',selected_month,'current_month',month_now,'next_month',next_month,'shop_rate',shop_rate,
      'own_member_id',(select member_id from public.users where shop_id=p_shop and uid=p_actor),
      'requests',coalesce((
        select jsonb_agg(jsonb_build_object('id',r.id,'state',r.state,'member_id',u.member_id,
          'name',u.display_name,'leader_id',l.member_id,'leader_name',l.display_name,'base_rate',r.base_rate,
          'tiers',r.tiers,'recipient',r.promoter_uid=p_actor,'requested_at',r.requested_at,
          'signup_referrer_id',case when is_admin then signup.referrer_id end)
          order by r.requested_at desc,r.id)
        from shop_finance_private.promoter_team_requests r
        join public.users u on u.shop_id=r.shop_id and u.uid=r.promoter_uid
        join public.users l on l.shop_id=r.shop_id and l.uid=r.leader_uid
        left join lateral (
          select a.referral_member_id as referrer_id from public.membership_applications a
          where a.shop_id=r.shop_id and a.line_uid=r.promoter_uid order by a.requested_at desc limit 1
        ) signup on is_admin
        where r.shop_id=p_shop and r.state in ('AwaitingConsent','AwaitingApproval')
          and (is_admin or p_actor in (r.promoter_uid,r.leader_uid))
      ),'[]'::jsonb),
      'leaders',case when is_admin then coalesce((
        select jsonb_agg(jsonb_build_object('member_id',u.member_id,'name',u.display_name) order by u.member_id)
        from public.users u
        where u.shop_id=p_shop and u.role='Promoter' and u.status='Active' and not exists (
          select 1 from shop_finance_private.current_promoter_team_assignments a
          where a.shop_id=u.shop_id and a.promoter_uid=u.uid and a.leader_uid is not null
        )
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
      update shop_finance_private.promoter_team_requests set state='AwaitingApproval', consented_at=clock_timestamp()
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
    perform 1 from public.users where shop_id=p_shop and uid=member_uid
      and role='Promoter' and status='Active' for share;
    if not found then return jsonb_build_object('code','TEAM_PROMOTER_REQUIRED'); end if;
  else
    select uid into member_uid from public.users
      where shop_id=p_shop and member_id=p_member
        and (p_action='remove' or (role='Promoter' and status='Active'));
    if not found then return jsonb_build_object('code','TEAM_PROMOTER_REQUIRED'); end if;
  end if;

  select leader_uid,base_rate into prior_leader,prior_base from shop_finance_private.current_promoter_team_assignments
    where shop_id=p_shop and promoter_uid=member_uid;
  if approving and prior_leader is distinct from invitation.previous_leader_uid then
    return jsonb_build_object('code','TEAM_REQUEST_STALE');
  end if;

  if p_action not in ('assign','remove','approve') then return jsonb_build_object('code','TEAM_ACCESS_REQUIRED'); end if;
  if not is_admin and not actor_can_manage then return jsonb_build_object('code','TEAM_MEMBER_MUST_LEAVE'); end if;
  if not is_admin and prior_leader is not null and prior_leader<>p_actor then
    return jsonb_build_object('code','TEAM_ADMIN_TRANSFER_REQUIRED');
  end if;
  if p_action='remove' then
    if prior_leader is not null then
      insert into shop_finance_private.promoter_team_assignments values(p_shop,member_uid,clock_timestamp(),null,0);
    end if;
    return jsonb_build_object('code','OK');
  end if;

  if not approving and is_admin then
    select uid into target_leader from public.users where shop_id=p_shop and member_id=p_leader
      and role='Promoter' and status='Active';
  elsif not approving then
    target_leader := p_actor;
  end if;
  perform 1 from public.users where shop_id=p_shop and uid=target_leader
    and status='Active' and role='Promoter' for share;
  if not found then return jsonb_build_object('code','TEAM_LEADER_REQUIRED'); end if;
  if exists (select 1 from shop_finance_private.current_promoter_team_assignments
    where shop_id=p_shop and promoter_uid=target_leader and leader_uid is not null)
    then return jsonb_build_object('code','TEAM_MEMBER_MUST_LEAVE'); end if;
  if member_uid=target_leader or exists (
    select 1 from shop_finance_private.current_promoter_team_assignments
    where shop_id=p_shop and leader_uid=member_uid
  ) then return jsonb_build_object('code','TEAM_SINGLE_LEVEL'); end if;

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

  -- A new assignment or transfer is only applied after the invitee consents
  -- and an active shop admin approves the exact proposed terms.
  if not approving and prior_leader is distinct from target_leader then
    insert into shop_finance_private.promoter_team_requests
      (shop_id,promoter_uid,leader_uid,previous_leader_uid,base_rate,tiers,requested_by)
    values(p_shop,member_uid,target_leader,prior_leader,terms_base,terms_tiers,p_actor)
    on conflict (shop_id,promoter_uid)
      where state in ('AwaitingConsent','AwaitingApproval') do nothing;
    if not found then return jsonb_build_object('code','TEAM_REQUEST_EXISTS'); end if;
    return jsonb_build_object('code','OK','state','AwaitingConsent');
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
  else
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

commit;
