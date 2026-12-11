begin;

create table shop_finance_private.promoter_team_leaders (
  shop_id text not null,
  uid text not null,
  primary key (shop_id, uid)
);

-- Effective-dated team assignments are retained for the first daily claim of
-- each player/promoter pair. Existing claims predate all team assignments.
create table shop_finance_private.promoter_team_assignments (
  shop_id text not null,
  promoter_uid text not null,
  effective_at timestamptz not null,
  leader_uid text,
  base_rate numeric not null,
  primary key (shop_id, promoter_uid, effective_at),
  check (leader_uid is distinct from promoter_uid),
  check (base_rate between 0 and 1)
);
create index player_referral_pair_first_idx
  on shop_finance_private.player_referral_days (shop_id, player_uid, referrer_uid, claimed_at);

create table shop_finance_private.promoter_team_referrals (
  shop_id text not null,
  player_uid text not null,
  promoter_uid text not null,
  leader_uid text not null,
  base_rate numeric not null,
  claimed_at timestamptz not null,
  primary key (shop_id, player_uid, promoter_uid)
);

create function shop_finance_private.snapshot_promoter_team_referral()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  insert into shop_finance_private.promoter_team_referrals
    (shop_id,player_uid,promoter_uid,leader_uid,base_rate,claimed_at)
  select new.shop_id,new.player_uid,new.referrer_uid,a.leader_uid,a.base_rate,new.claimed_at
  from (
    select leader_uid,base_rate from shop_finance_private.promoter_team_assignments
    where shop_id=new.shop_id and promoter_uid=new.referrer_uid and effective_at<=new.claimed_at
    order by effective_at desc limit 1
  ) a
  join public.users leader on leader.shop_id=new.shop_id and leader.uid=a.leader_uid
    and leader.role='Promoter' and leader.status='Active'
  where not exists (
    select 1 from shop_finance_private.player_referral_days prior
    where prior.shop_id=new.shop_id and prior.player_uid=new.player_uid
      and prior.referrer_uid=new.referrer_uid and prior.business_day<>new.business_day
  )
  on conflict (shop_id,player_uid,promoter_uid) do nothing;
  return null;
end;
$$;
revoke all on function shop_finance_private.snapshot_promoter_team_referral() from public,anon,authenticated,service_role;
create trigger snapshot_promoter_team_referral after insert on shop_finance_private.player_referral_days
  for each row execute function shop_finance_private.snapshot_promoter_team_referral();

create table shop_finance_private.promoter_team_targets (
  shop_id text not null,
  leader_uid text not null,
  promoter_uid text not null,
  effective_month date not null,
  tiers jsonb not null,
  primary key (shop_id, leader_uid, promoter_uid, effective_month)
);

create table shop_finance_private.promoter_team_months (
  shop_id text not null,
  leader_uid text not null,
  promoter_uid text not null,
  month date not null,
  stake numeric not null,
  base_amount numeric not null,
  bonus_amount numeric not null,
  leader_amount numeric not null,
  primary key (shop_id, leader_uid, promoter_uid, month)
);

alter table public.referral_commission_credits
  add column team_leader_uid text,
  add column team_leader_amount numeric not null default 0,
  add column team_bonus_amount numeric not null default 0,
  add constraint referral_team_budget check (
    team_leader_amount >= 0 and team_bonus_amount >= 0
    and team_leader_amount + team_bonus_amount <= amount
  );

create function shop_finance_private.promoter_month(p_time timestamptz)
returns date language sql immutable set search_path='' as $$
  select date_trunc('month', (p_time at time zone 'Asia/Bangkok') - interval '6 hours')::date
$$;

create function shop_finance_private.promoter_tier_bonus(p_before numeric,p_after numeric,p_tiers jsonb,p_cap numeric)
returns numeric language sql immutable set search_path='' as $$
  with tiers as (
    select (tier->>'threshold')::numeric as threshold,
           (tier->>'extra_rate')::numeric as extra_rate
    from jsonb_array_elements(p_tiers) tier
  ), bands as (
    select *, lead(threshold,1,p_after) over (order by threshold) as next_threshold from tiers
  )
  select coalesce(sum(greatest(0,least(p_after,next_threshold)-greatest(p_before,threshold))
    * least(extra_rate,p_cap)),0) from bands
$$;

create function public.manage_promoter_team(
  p_shop text,p_actor text,p_action text,p_member text,p_leader text,p_base numeric,p_tiers jsonb,p_month date,p_admin boolean
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  actor_role text;
  member_uid text;
  target_leader text;
  prior_leader text;
  prior_base numeric;
  actor_leads boolean;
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
  select exists(select 1 from shop_finance_private.promoter_team_leaders where shop_id=p_shop and uid=p_actor)
    into actor_leads;
  select comm_rate into shop_rate from public.system_settings where shop_id=p_shop;
  shop_rate := coalesce(shop_rate,0.01);
  selected_month := coalesce(p_month,month_now);

  if p_action='read' then
    return jsonb_build_object('code','OK','is_admin',is_admin,'can_manage',actor_leads,
      'month',selected_month,'current_month',month_now,'next_month',next_month,'shop_rate',shop_rate,
      'own_member_id',(select member_id from public.users where shop_id=p_shop and uid=p_actor),
      'leaders',case when is_admin then coalesce((
        select jsonb_agg(jsonb_build_object('member_id',u.member_id,'name',u.display_name) order by u.member_id)
        from shop_finance_private.promoter_team_leaders l join public.users u using(shop_id,uid)
        where l.shop_id=p_shop and u.role='Promoter' and u.status='Active'
      ),'[]'::jsonb) else '[]'::jsonb end,
      'rows',coalesce((
        with latest as (
          select distinct on (promoter_uid) * from shop_finance_private.promoter_team_assignments
          where shop_id=p_shop order by promoter_uid,effective_at desc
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

  select uid into member_uid from public.users
    where shop_id=p_shop and member_id=p_member
      and (p_action in ('disable','remove') or (role='Promoter' and status='Active'));
  if not found then return jsonb_build_object('code','TEAM_PROMOTER_REQUIRED'); end if;
  select leader_uid,base_rate into prior_leader,prior_base from shop_finance_private.promoter_team_assignments
    where shop_id=p_shop and promoter_uid=member_uid order by effective_at desc limit 1;

  if p_action in ('enable','disable') then
    if not is_admin then return jsonb_build_object('code','TEAM_ACCESS_REQUIRED'); end if;
    if p_action='enable' then
      if prior_leader is not null then return jsonb_build_object('code','TEAM_SINGLE_LEVEL'); end if;
      insert into shop_finance_private.promoter_team_leaders values(p_shop,member_uid) on conflict do nothing;
    else
      delete from shop_finance_private.promoter_team_leaders where shop_id=p_shop and uid=member_uid;
      insert into shop_finance_private.promoter_team_assignments
      select p_shop,a.promoter_uid,clock_timestamp(),null,0 from (
        select distinct on (promoter_uid) promoter_uid,leader_uid
        from shop_finance_private.promoter_team_assignments where shop_id=p_shop
        order by promoter_uid,effective_at desc
      ) a where a.leader_uid=member_uid;
    end if;
    return jsonb_build_object('code','OK');
  end if;

  if p_action not in ('assign','remove') or (not is_admin and not actor_leads) then
    return jsonb_build_object('code','TEAM_ACCESS_REQUIRED');
  end if;
  if not is_admin and prior_leader is not null and prior_leader<>p_actor then
    return jsonb_build_object('code','TEAM_ADMIN_TRANSFER_REQUIRED');
  end if;
  if p_action='remove' then
    if prior_leader is not null then
      insert into shop_finance_private.promoter_team_assignments values(p_shop,member_uid,clock_timestamp(),null,0);
    end if;
    return jsonb_build_object('code','OK');
  end if;

  if is_admin then
    select uid into target_leader from public.users where shop_id=p_shop and member_id=p_leader
      and role='Promoter' and status='Active';
  else
    target_leader := p_actor;
  end if;
  if not exists (select 1 from shop_finance_private.promoter_team_leaders where shop_id=p_shop and uid=target_leader)
    then return jsonb_build_object('code','TEAM_LEADER_REQUIRED'); end if;
  if exists (select 1 from shop_finance_private.promoter_team_leaders where shop_id=p_shop and uid=member_uid)
    then return jsonb_build_object('code','TEAM_SINGLE_LEVEL'); end if;

  if p_base is null or p_base not between 0 and shop_rate or p_base<>round(p_base,4)
    or jsonb_typeof(p_tiers) is distinct from 'array' then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
  if jsonb_array_length(p_tiers)>3 then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
  for tier in select value from jsonb_array_elements(p_tiers) loop
    if jsonb_typeof(tier->'threshold') is distinct from 'number'
      or jsonb_typeof(tier->'extra_rate') is distinct from 'number' then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
    threshold := (tier->>'threshold')::numeric;
    extra := (tier->>'extra_rate')::numeric;
    if threshold<=prior_threshold or threshold>999999999 or threshold<>round(threshold,2)
      or extra<=prior_extra or extra<>round(extra,4) or p_base+extra>shop_rate
    then return jsonb_build_object('code','TEAM_RATE_INVALID'); end if;
    prior_threshold := threshold;
    prior_extra := extra;
  end loop;

  if prior_leader is distinct from target_leader or prior_base is distinct from p_base then
    insert into shop_finance_private.promoter_team_assignments
      values(p_shop,member_uid,clock_timestamp(),target_leader,p_base);
  end if;

  target_month := case when exists (select 1 from shop_finance_private.promoter_team_targets
    where shop_id=p_shop and leader_uid=target_leader and promoter_uid=member_uid)
    then next_month else month_now end;
  if p_tiers is distinct from (select tiers from shop_finance_private.promoter_team_targets
    where shop_id=p_shop and leader_uid=target_leader and promoter_uid=member_uid and effective_month<next_month
    order by effective_month desc limit 1) then
    insert into shop_finance_private.promoter_team_targets values(p_shop,target_leader,member_uid,target_month,p_tiers)
      on conflict (shop_id,leader_uid,promoter_uid,effective_month) do update set tiers=excluded.tiers;
  else
    delete from shop_finance_private.promoter_team_targets
    where shop_id=p_shop and leader_uid=target_leader and promoter_uid=member_uid and effective_month=next_month;
  end if;
  return jsonb_build_object('code','OK');
end;
$$;

revoke all on function public.manage_promoter_team(text,text,text,text,text,numeric,jsonb,date,boolean) from public,anon,authenticated;
grant execute on function public.manage_promoter_team(text,text,text,text,text,numeric,jsonb,date,boolean) to service_role;

create or replace function shop_finance_private.credit_round_referrals()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  rate numeric;
  credited record;
  assignment shop_finance_private.promoter_team_referrals%rowtype;
  month_now date := shop_finance_private.promoter_month(coalesce(new.settled_at,statement_timestamp()));
  tiers jsonb;
  stake_after numeric;
  child_base numeric;
  child_bonus numeric;
  head_credit numeric;
  new_credits uuid[] := array[]::uuid[];
begin
  if current_setting('role', true) in ('anon','authenticated') then
    raise exception 'REFERRAL_SETTLEMENT_REQUIRES_SERVICE';
  end if;
  if current_setting('shop_finance.skip_referral_recovery', true) = 'on' then return null; end if;
  select comm_rate into rate from public.system_settings where shop_id = new.shop_id;
  rate := coalesce(rate, 0.01);
  if not (rate > 0 and rate <= 1) then return null; end if;
  for credited in
    with eligible as (
      select b.bet_id, b.uid as player_uid, b.amount as stake, b.created_at, b.daily_referral_recorded, promoter.uid, round(b.amount * rate, 2) as amount
      from public.bets b
      join public.users player on player.shop_id = b.shop_id and player.uid = b.uid
      join public.users promoter on promoter.shop_id = b.shop_id and (
        (b.daily_referral_recorded and promoter.uid = b.daily_referrer_uid) or
        (not b.daily_referral_recorded and promoter.member_id = player.referrer_uid)
      )
      where b.shop_id = new.shop_id and b.round_id = new.round_id and b.status = 'Win'
        and ((b.play_mode = 'private' and not coalesce(b.cash_table, false)) or b.player_scanned_table) and b.payout > 0
        and promoter.uid <> player.uid and promoter.role = 'Promoter' and promoter.status = 'Active'
    ), recorded as (
      insert into public.referral_commission_credits(shop_id,bet_id,round_id,referrer_uid,amount)
      select new.shop_id,bet_id,new.round_id,uid,amount from eligible where amount > 0
      on conflict (shop_id,bet_id) do nothing returning bet_id
    )
    select e.* from recorded join eligible e using(bet_id) order by e.bet_id
  loop
    new_credits := array_append(new_credits,credited.bet_id);
    child_base := credited.amount;
    child_bonus := 0;
    head_credit := 0;
    if credited.daily_referral_recorded then
      select a.* into assignment
      from shop_finance_private.promoter_team_referrals a
      where a.shop_id=new.shop_id and a.promoter_uid=credited.uid
        and a.player_uid=credited.player_uid and a.claimed_at<=credited.created_at;

      -- Existing pairs with no assignment at their first claim keep the
      -- regular credit. An old team keeps its share after a transfer.
      if assignment.leader_uid is not null and exists (
        select 1 from public.users where shop_id=new.shop_id and uid=assignment.leader_uid
      ) then
        select t.tiers into tiers from shop_finance_private.promoter_team_targets t
        where t.shop_id=new.shop_id and t.leader_uid=assignment.leader_uid and t.promoter_uid=credited.uid
          and t.effective_month<=month_now order by t.effective_month desc limit 1;

        insert into shop_finance_private.promoter_team_months as m
          values(new.shop_id,assignment.leader_uid,credited.uid,month_now,credited.stake,0,0,0)
          on conflict (shop_id,leader_uid,promoter_uid,month) do update set stake=m.stake+excluded.stake
          returning stake into stake_after;

        child_base := least(credited.amount,round(credited.stake*assignment.base_rate,2));
        child_bonus := least(credited.amount-child_base,round(shop_finance_private.promoter_tier_bonus(
          stake_after-credited.stake,stake_after,coalesce(tiers,'[]'::jsonb),greatest(0,rate-assignment.base_rate)
        ),2));
        head_credit := credited.amount-child_base-child_bonus;
        update public.referral_commission_credits set team_leader_uid=assignment.leader_uid,
          team_leader_amount=head_credit,team_bonus_amount=child_bonus
          where shop_id=new.shop_id and bet_id=credited.bet_id;
        update shop_finance_private.promoter_team_months
          set base_amount=base_amount+child_base,bonus_amount=bonus_amount+child_bonus,
              leader_amount=promoter_team_months.leader_amount+head_credit
          where shop_id=new.shop_id and leader_uid=assignment.leader_uid
            and promoter_uid=credited.uid and month=month_now;
      end if;
    end if;
  end loop;

  -- Aggregate once per account and keep one full-cost row per bill for the
  -- existing finance reports. Lock wallet rows in uid order.
  for credited in
    select uid,sum(delta) as total from (
      select referrer_uid as uid,amount-team_leader_amount as delta
      from public.referral_commission_credits
      where shop_id=new.shop_id and bet_id=any(new_credits)
      union all
      select team_leader_uid,team_leader_amount from public.referral_commission_credits
      where shop_id=new.shop_id and bet_id=any(new_credits)
    ) shares where delta>0 group by uid order by uid
  loop
    update public.users set commission_balance=coalesce(commission_balance,0)+credited.total
      where shop_id=new.shop_id and uid=credited.uid and (
        (role='Promoter' and status='Active') or not exists (
          select 1 from public.referral_commission_credits
          where shop_id=new.shop_id and bet_id=any(new_credits) and referrer_uid=credited.uid
            and amount>team_leader_amount
        )
      );
    if not found then raise exception 'REFERRAL_WALLET_UNAVAILABLE'; end if;
  end loop;
  return null;
end $$;

create view public.referral_wallet_entries with (security_invoker=true) as
  select shop_id,bet_id,referrer_uid,credited_at,amount-team_leader_amount-team_bonus_amount as amount,
    'ค่าแนะนำ'::text as type
  from public.referral_commission_credits where amount>team_leader_amount+team_bonus_amount
  union all
  select shop_id,bet_id,referrer_uid,credited_at,team_bonus_amount,'โบนัสทีมแนะนำ'
  from public.referral_commission_credits where team_bonus_amount>0
  union all
  select shop_id,bet_id,team_leader_uid,credited_at,team_leader_amount,'ส่วนแบ่งหัวหน้าทีม'
  from public.referral_commission_credits where team_leader_amount>0;
revoke all on public.referral_wallet_entries from public,anon,authenticated;
grant select on public.referral_wallet_entries to service_role;
create index referral_commission_team_leader_idx
  on public.referral_commission_credits(shop_id,team_leader_uid,credited_at desc) where team_leader_amount>0;

commit;
