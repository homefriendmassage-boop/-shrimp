begin;

create table shop_finance_private.promoter_exits (
  id uuid primary key default gen_random_uuid(),
  shop_id text not null,
  promoter_uid text not null,
  leader_uid text,
  state text not null check (state in ('Pending','Approved','Rejected')),
  requested_at timestamptz not null default clock_timestamp(),
  decided_at timestamptz,
  decided_by text,
  decision_tx bigint,
  transfers jsonb not null default '{}'::jsonb
);
create unique index promoter_exit_pending on shop_finance_private.promoter_exits (shop_id,promoter_uid) where state='Pending';
create index promoter_exit_history on shop_finance_private.promoter_exits (shop_id,promoter_uid,decided_at desc) where state='Approved';

create table shop_finance_private.promoter_handover_routes (
  shop_id text not null,
  original_leader_uid text not null,
  promoter_uid text not null,
  effective_at timestamptz not null,
  successor_uid text not null,
  exit_id uuid not null references shop_finance_private.promoter_exits(id),
  primary key (shop_id,original_leader_uid,promoter_uid,effective_at)
);

create table shop_finance_private.promoter_no_credit_bills (
  shop_id text not null,
  bet_id uuid not null,
  primary key (shop_id,bet_id)
);

create function shop_finance_private.promoter_leader_payee(p_shop text,p_original text,p_promoter text,p_at timestamptz)
returns text language sql stable set search_path='' as $$
  select coalesce((select successor_uid from shop_finance_private.promoter_handover_routes
    where shop_id=p_shop and original_leader_uid=p_original and promoter_uid=p_promoter and effective_at<=p_at
    order by effective_at desc limit 1),p_original)
$$;
revoke all on function shop_finance_private.promoter_leader_payee(text,text,text,timestamptz) from public,anon,authenticated,service_role;

create function shop_finance_private.guard_promoter_exit()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if old.role='Promoter' and new.role is distinct from old.role and not exists (
    select 1 from shop_finance_private.promoter_exits
    where shop_id=old.shop_id and promoter_uid=old.uid and state='Approved' and decision_tx=txid_current()
  ) then raise exception 'PROMOTER_EXIT_REQUIRED'; end if;
  return new;
end $$;
revoke all on function shop_finance_private.guard_promoter_exit() from public,anon,authenticated,service_role;
create trigger guard_promoter_exit before update of role on public.users
  for each row execute function shop_finance_private.guard_promoter_exit();

create function public.manage_promoter_exit(
  p_shop text,p_actor text,p_action text,p_admin boolean,p_member text,p_request uuid,
  p_expected numeric,p_routes jsonb,p_transfers jsonb
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  actor public.users%rowtype;
  member public.users%rowtype;
  item shop_finance_private.promoter_exits%rowtype;
  last_leader text;
  cutover_at timestamptz;
  routes jsonb;
  route_rows jsonb;
  wallet_transfers jsonb;
  balance numeric;
begin
  if p_admin is null or p_action is null or p_action not in ('read','submit','approve','reject','close_team') then
    return jsonb_build_object('code','EXIT_INVALID');
  end if;
  if p_action<>'read' then
    perform 1 from public.shops where shop_id=p_shop and lower(status)='active' for update;
  else
    perform 1 from public.shops where shop_id=p_shop and lower(status)='active';
  end if;
  if not found then return jsonb_build_object('code','SHOP_NOT_AVAILABLE'); end if;
  select * into actor from public.users where shop_id=p_shop and uid=p_actor and status='Active';
  if not found or (p_admin and actor.role not in ('Admin','Superadmin'))
    or (not p_admin and (actor.role<>'Promoter' or not actor.promoter_team_only)) then
    return jsonb_build_object('code','TEAM_ACCESS_REQUIRED');
  end if;

  if p_action in ('approve','reject') and p_admin then
    select * into item from shop_finance_private.promoter_exits
      where shop_id=p_shop and id=p_request and state='Pending' for update;
    if not found then return jsonb_build_object('code','EXIT_INVALID'); end if;
    if p_action='reject' then
      update shop_finance_private.promoter_exits set state='Rejected',decided_at=clock_timestamp(),decided_by=p_actor
        where id=item.id;
      return jsonb_build_object('code','OK');
    end if;
  end if;

  if p_action='read' and p_admin and p_member is null then
    return jsonb_build_object('code','OK','requests',coalesce((
      select jsonb_agg(jsonb_build_object('id',e.id,'member_id',u.member_id,'name',u.display_name,
        'balance',coalesce(u.commission_balance,0),'leader_id',l.member_id,'leader_name',l.display_name)
        order by e.requested_at)
      from shop_finance_private.promoter_exits e
      join public.users u on u.shop_id=e.shop_id and u.uid=e.promoter_uid
      join public.users l on l.shop_id=e.shop_id and l.uid=e.leader_uid
      where e.shop_id=p_shop and e.state='Pending'
    ),'[]'::jsonb));
  end if;

  if p_action in ('approve','close_team') and p_admin then
    -- Bet placement takes the round lock before writing its bill.
    perform 1 from public.rounds where shop_id=p_shop and status is distinct from 'Ended'
      order by round_id for update;
    if exists(select 1 from public.rounds where shop_id=p_shop and status='Open') then
      return jsonb_build_object('code','EXIT_ROUND_OPEN');
    end if;
  end if;
  select * into member from public.users u where u.shop_id=p_shop and (
    (not p_admin and u.uid=p_actor) or (p_admin and (
      (p_action='approve' and u.uid=item.promoter_uid)
      or (p_action in ('read','close_team') and u.member_id=p_member)
    )));
  if found and p_action<>'read' then
    select * into member from public.users where shop_id=p_shop and uid=member.uid for no key update;
  end if;
  if not found or member.role<>'Promoter' or (p_admin and (
    (p_action='approve' and not member.promoter_team_only)
    or (p_action in ('read','close_team') and member.promoter_team_only)
  )) then return jsonb_build_object('code','EXIT_INVALID'); end if;
  balance := coalesce(member.commission_balance,0);

  if member.promoter_team_only then
    select leader_uid into last_leader from shop_finance_private.promoter_team_assignments
      where shop_id=p_shop and promoter_uid=member.uid and leader_uid is not null
      order by effective_at desc limit 1;
  else
    select coalesce(jsonb_agg(jsonb_build_object('original',a.leader_uid,'promoter',a.promoter_uid,
      'member_id',u.member_id,'name',u.display_name)),'[]'::jsonb) into route_rows
    from (select distinct leader_uid,promoter_uid from shop_finance_private.promoter_team_referrals where shop_id=p_shop) a
    join public.users u on u.shop_id=p_shop and u.uid=a.promoter_uid
    where shop_finance_private.promoter_leader_payee(p_shop,a.leader_uid,a.promoter_uid,statement_timestamp())=member.uid;
  end if;

  if p_action='read' then
    return jsonb_build_object('code','OK','balance',balance,
      'leader',(select jsonb_build_object('member_id',member_id,'name',display_name) from public.users where shop_id=p_shop and uid=last_leader),
      'pending',exists(select 1 from shop_finance_private.promoter_exits where shop_id=p_shop and promoter_uid=member.uid and state='Pending'),
      'routes',coalesce(route_rows,'[]'::jsonb),
      'has_members',exists(select 1 from shop_finance_private.current_promoter_team_assignments where shop_id=p_shop and leader_uid=member.uid));
  end if;

  if p_action='submit' and not p_admin then
    if last_leader is null or not shop_finance_private.is_store_promoter(p_shop,last_leader) then
      return jsonb_build_object('code','EXIT_NO_RECIPIENT');
    end if;
    if p_expected is distinct from balance then return jsonb_build_object('code','EXIT_BALANCE_CHANGED'); end if;
    insert into shop_finance_private.promoter_exits(shop_id,promoter_uid,leader_uid,state)
      values(p_shop,member.uid,last_leader,'Pending') on conflict do nothing;
    return jsonb_build_object('code','OK');
  end if;

  if not p_admin or p_action not in ('approve','close_team') then return jsonb_build_object('code','EXIT_INVALID'); end if;
  if exists (select 1 from public.topup_requests where shop_id=p_shop and uid=member.uid and type='ถอนโบนัส' and status='Pending') then
    return jsonb_build_object('code','EXIT_WITHDRAWAL_PENDING');
  end if;
  if p_expected is distinct from balance then return jsonb_build_object('code','EXIT_BALANCE_CHANGED'); end if;
  if exists (
    select 1 from public.bets b
    join public.rounds r on r.shop_id=b.shop_id and r.round_id=b.round_id
    join public.users player on player.shop_id=b.shop_id and player.uid=b.uid
    left join shop_finance_private.promoter_team_referrals a
      on a.shop_id=b.shop_id and a.player_uid=b.uid and a.promoter_uid=b.daily_referrer_uid and a.claimed_at<=b.created_at
    where b.shop_id=p_shop and r.status is distinct from 'Ended' and b.status is distinct from 'Cancelled'
      and ((b.play_mode='private' and not coalesce(b.cash_table,false)) or b.player_scanned_table)
      and ((b.daily_referral_recorded and b.daily_referrer_uid=member.uid)
        or (not b.daily_referral_recorded and player.referrer_uid=member.member_id)
        or shop_finance_private.promoter_leader_payee(p_shop,a.leader_uid,a.promoter_uid,b.created_at)=member.uid)
  ) then return jsonb_build_object('code','EXIT_BILLS_PENDING'); end if;

  if p_action='approve' then
    if last_leader is distinct from item.leader_uid then return jsonb_build_object('code','EXIT_TEAM_CHANGED'); end if;
    if not shop_finance_private.is_store_promoter(p_shop,last_leader) then return jsonb_build_object('code','EXIT_NO_RECIPIENT'); end if;
    wallet_transfers := jsonb_build_object(last_leader,balance);
  else
    if exists (select 1 from shop_finance_private.current_promoter_team_assignments where shop_id=p_shop and leader_uid=member.uid) then
      return jsonb_build_object('code','EXIT_TEAM_NOT_EMPTY');
    end if;
    if exists (
      select 1 from shop_finance_private.promoter_exits
      where shop_id=p_shop and leader_uid=member.uid and state='Pending'
    ) then return jsonb_build_object('code','EXIT_MEMBER_REQUEST_PENDING'); end if;
    if jsonb_typeof(p_routes) is distinct from 'object' or jsonb_typeof(p_transfers) is distinct from 'object' then
      return jsonb_build_object('code','EXIT_INVALID');
    end if;
    if exists (select 1 from jsonb_each(p_transfers) entry where jsonb_typeof(entry.value)<>'number') then
      return jsonb_build_object('code','EXIT_INVALID');
    end if;
    if exists (
      select 1 from jsonb_each_text(p_transfers) t
      left join public.users u on u.shop_id=p_shop and u.member_id=t.key
      where t.value::numeric<=0 or round(t.value::numeric,2)<>t.value::numeric
        or u.uid is null or u.uid=member.uid or not shop_finance_private.is_store_promoter(p_shop,u.uid)
    ) or (select coalesce(sum(value::numeric),0) from jsonb_each_text(p_transfers))<>balance then
      return jsonb_build_object('code','EXIT_TRANSFER_INVALID');
    end if;
    select coalesce(jsonb_object_agg(u.uid,t.value),'{}'::jsonb) into wallet_transfers
      from jsonb_each(p_transfers) t join public.users u on u.shop_id=p_shop and u.member_id=t.key;
    select jsonb_agg(r.value || jsonb_build_object('successor',u.uid)) into routes
      from jsonb_array_elements(route_rows) r
      left join public.users u on u.shop_id=p_shop and u.member_id=p_routes->>(r.value->>'member_id');
    if exists (select 1 from jsonb_array_elements(routes) r where r.value->>'successor' is null
      or r.value->>'successor'=member.uid or not shop_finance_private.is_store_promoter(p_shop,r.value->>'successor')) then
      return jsonb_build_object('code','EXIT_ROUTES_REQUIRED');
    end if;
    insert into shop_finance_private.promoter_exits(shop_id,promoter_uid,state)
      values(p_shop,member.uid,'Pending') returning * into item;
  end if;

  cutover_at := clock_timestamp();
  update shop_finance_private.promoter_exits set state='Approved',decided_at=cutover_at,
    decided_by=p_actor,decision_tx=txid_current(),transfers=wallet_transfers where id=item.id;
  insert into shop_finance_private.promoter_handover_routes
  select p_shop,r.value->>'original',r.value->>'promoter',cutover_at,r.value->>'successor',item.id
    from jsonb_array_elements(routes) r;
  if member.promoter_team_only then
    insert into shop_finance_private.promoter_team_assignments values(p_shop,member.uid,cutover_at,null,0);
  end if;
  update public.users u set commission_balance=coalesce(u.commission_balance,0)+t.value::numeric
    from jsonb_each_text(wallet_transfers) t where u.shop_id=p_shop and u.uid=t.key and t.value::numeric>0;
  update public.users set commission_balance=0,role='Customer',promoter_team_only=false
    where shop_id=p_shop and uid=member.uid;
  return jsonb_build_object('code','OK');
end $$;
revoke all on function public.manage_promoter_exit(text,text,text,boolean,text,uuid,numeric,jsonb,jsonb)
  from public,anon,authenticated;
grant execute on function public.manage_promoter_exit(text,text,text,boolean,text,uuid,numeric,jsonb,jsonb) to service_role;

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
  head_payee text;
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
      select b.bet_id, b.uid as player_uid, b.amount as stake, b.created_at, b.daily_referral_recorded, promoter.uid, promoter.role='Promoter' as pay_child, round(b.amount * rate, 2) as amount
      from public.bets b
      join public.users player on player.shop_id = b.shop_id and player.uid = b.uid
      join public.users promoter on promoter.shop_id = b.shop_id and (
        (b.daily_referral_recorded and promoter.uid = b.daily_referrer_uid) or
        (not b.daily_referral_recorded and promoter.member_id = player.referrer_uid)
      )
      where b.shop_id = new.shop_id and b.round_id = new.round_id and b.status = 'Win'
        and not exists (select 1 from shop_finance_private.promoter_no_credit_bills n
          where n.shop_id=b.shop_id and n.bet_id=b.bet_id)
        and ((b.play_mode = 'private' and not coalesce(b.cash_table, false)) or b.player_scanned_table) and b.payout > 0
        and promoter.uid <> player.uid and promoter.status = 'Active' and (
          promoter.role='Promoter' or (promoter.role='Customer' and b.daily_referral_recorded and exists (
            select 1 from shop_finance_private.promoter_exits e where e.shop_id=b.shop_id
              and e.promoter_uid=promoter.uid and e.state='Approved' and e.leader_uid is not null and e.decided_at<=b.created_at
          ) and exists (
            select 1 from shop_finance_private.promoter_team_referrals a where a.shop_id=b.shop_id
              and a.player_uid=b.uid and a.promoter_uid=promoter.uid and a.claimed_at<=b.created_at
          ))
        )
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
      -- regular credit. A regular team transfer preserves the original terms;
      -- closing that team can redirect only the leader's recorded share.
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
        head_payee := shop_finance_private.promoter_leader_payee(
          new.shop_id,assignment.leader_uid,credited.uid,credited.created_at);
        if not credited.pay_child and head_credit=0 then
          insert into shop_finance_private.promoter_no_credit_bills values(new.shop_id,credited.bet_id);
          delete from public.referral_commission_credits where shop_id=new.shop_id and bet_id=credited.bet_id;
          continue;
        end if;
        update public.referral_commission_credits set team_leader_uid=head_payee,
          amount=case when credited.pay_child then amount else head_credit end,
          team_leader_amount=head_credit,team_bonus_amount=case when credited.pay_child then child_bonus else 0 end
          where shop_id=new.shop_id and bet_id=credited.bet_id;
        update shop_finance_private.promoter_team_months
          set base_amount=base_amount+case when credited.pay_child then child_base else 0 end,
              bonus_amount=bonus_amount+case when credited.pay_child then child_bonus else 0 end,
              leader_amount=promoter_team_months.leader_amount+case when head_payee=assignment.leader_uid then head_credit else 0 end
          where shop_id=new.shop_id and leader_uid=assignment.leader_uid
            and promoter_uid=credited.uid and month=month_now;
        if head_payee<>assignment.leader_uid and head_credit>0 then
          insert into shop_finance_private.promoter_team_months as m
            values(new.shop_id,head_payee,credited.uid,month_now,0,0,0,head_credit)
          on conflict (shop_id,leader_uid,promoter_uid,month) do update
            set leader_amount=m.leader_amount+excluded.leader_amount;
        end if;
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

create or replace function public.claim_daily_player_referral(p_shop text, p_player text, p_member text)
returns void language sql security definer set search_path = '' as $$
  insert into shop_finance_private.player_referral_days
    (shop_id, player_uid, business_day, referrer_uid, claimed_at)
  select p_shop, p_player,
    ((statement_timestamp() at time zone 'Asia/Bangkok') - interval '6 hours')::date,
    promoter.uid, statement_timestamp()
  from public.users promoter
  join public.shops shop on shop.shop_id = promoter.shop_id and lower(shop.status) = 'active'
  where promoter.shop_id = p_shop and promoter.member_id = p_member
    and promoter.uid <> p_player and promoter.status='Active' and (
      promoter.role='Promoter' or (promoter.role='Customer' and exists (
        select 1 from shop_finance_private.promoter_exits e where e.shop_id=p_shop
          and e.promoter_uid=promoter.uid and e.state='Approved' and e.leader_uid is not null
      ) and exists (
        select 1 from shop_finance_private.promoter_team_referrals a where a.shop_id=p_shop
          and a.promoter_uid=promoter.uid and a.player_uid=p_player
      ))
    )
  on conflict (shop_id, player_uid, business_day) do nothing;
$$;

commit;
