begin;

-- Confirmed withdrawals already enter the Pending queue under the member lock.
-- Approval remains the point that posts the debit. Reserve that amount for spend checks.
create function shop_finance_private.wallet_pending_amount(p_shop text, p_uid text)
returns numeric language sql stable set search_path = '' as $$
  select coalesce(sum(amount), 0)
  from public.topup_requests
  where shop_id = p_shop and uid = p_uid and type = 'ถอนเงิน' and status = 'Pending';
$$;
revoke all on function shop_finance_private.wallet_pending_amount(text,text) from public,anon,authenticated;
grant execute on function shop_finance_private.wallet_pending_amount(text,text) to service_role;

create or replace function public.place_player_private_bet(
  p_shop text, p_uid text, p_round text, p_id uuid, p_type text, p_amount numeric
) returns jsonb
language plpgsql security invoker set search_path = '' as $bet$
declare
  current_round public.rounds%rowtype;
  existing public.bets%rowtype;
  player public.users%rowtype;
  limits public.system_settings%rowtype;
  available numeric;
begin
  if p_id is null or p_type is null or p_type not in ('คู่', 'คี่')
    or p_amount is null or p_amount not between 0.01 and 999999999
    or p_amount <> round(p_amount, 2) then
    return jsonb_build_object('code', 'BET_INVALID');
  end if;

  select r.* into current_round from public.rounds r
    where r.shop_id = p_shop
    order by r.created_at desc nulls last, r.round_id desc limit 1 for update;

  select u.* into player from public.users u
    join public.shops s on s.shop_id = u.shop_id
    join public.membership_applications a on a.shop_id = u.shop_id and a.line_uid = u.uid and a.member_id = u.member_id
    where u.shop_id = p_shop and u.uid = p_uid and u.status = 'Active'
      and a.state = 'Approved' and lower(s.status) = 'active'
    for update of u;
  if not found or player.role = 'Promoter' then
    return jsonb_build_object('code', 'PLAYER_ACCESS_REQUIRED');
  end if;

  select * into existing from public.bets where bet_id = p_id;
  if found then
    if existing.shop_id = p_shop and existing.uid = p_uid and existing.round_id = p_round
      and existing.amount = p_amount and existing.bet_type = p_type and existing.play_mode = 'private' then
      return jsonb_build_object('code', 'PLACED', 'bet_id', p_id);
    end if;
    return jsonb_build_object('code', 'BET_INVALID');
  end if;

  if current_round.round_id is distinct from p_round or current_round.status is distinct from 'Open'
    or current_round.end_time_ms is null or current_round.end_time_ms <= extract(epoch from clock_timestamp()) * 1000 then
    return jsonb_build_object('code', 'ROUND_CLOSED');
  end if;
  if current_round.paused_bet_side = p_type then
    return jsonb_build_object('code', 'BET_SIDE_PAUSED');
  end if;
  select * into limits from public.system_settings where shop_id = p_shop;
  if p_amount not between coalesce(limits.min_bet, 20) and coalesce(limits.max_bet, 5000) then
    return jsonb_build_object('code', 'BET_LIMIT', 'min', coalesce(limits.min_bet, 20), 'max', coalesce(limits.max_bet, 5000));
  end if;
  if current_round.paused_bet_side is not null then
    select greatest(0, coalesce(sum(case when b.bet_type = current_round.paused_bet_side then b.amount
      when b.bet_type = p_type then -b.amount else 0 end), 0))
      into available from public.bets b
      where b.shop_id = p_shop and b.round_id = p_round and b.status is distinct from 'Cancelled';
    if p_amount > available then
      return jsonb_build_object('code', 'BET_SIDE_BALANCE_LIMIT', 'remaining', available);
    end if;
  end if;
  if player.wallet_round_limit is not null then
    select greatest(0, player.wallet_round_limit - coalesce(sum(b.amount), 0))
      into available from public.bets b
      where b.shop_id = p_shop and b.round_id = p_round and b.uid = p_uid
        and b.play_mode = 'private' and b.status is distinct from 'Cancelled';
    if p_amount > available then
      return jsonb_build_object('code', 'BET_MEMBER_ROUND_LIMIT', 'remaining', available, 'limit', player.wallet_round_limit);
    end if;
  end if;
  if coalesce(player.credit_balance, 0) - shop_finance_private.wallet_pending_amount(p_shop, p_uid) < p_amount then
    return jsonb_build_object('code', 'CREDIT_INSUFFICIENT');
  end if;
  insert into public.bets (bet_id, shop_id, round_id, uid, table_no, bet_type, amount, status, play_mode, payout)
    values (p_id, p_shop, p_round, p_uid, '-', p_type, p_amount, 'Active', 'private', 0);
  update public.users set credit_balance = credit_balance - p_amount where shop_id = p_shop and uid = p_uid;
  return jsonb_build_object('code', 'PLACED', 'bet_id', p_id);
end;
$bet$;

create or replace function public.read_player_live_state(p_shop text, p_uid text, p_table text, p_results boolean)
returns jsonb
language sql stable security definer set search_path = '' as $$
  with allowed as (
    select u.credit_balance, shop_finance_private.wallet_pending_amount(p_shop, p_uid) as pending
    from public.users u
    join public.shops s on s.shop_id = u.shop_id
    join public.membership_applications a on a.shop_id = u.shop_id and a.line_uid = u.uid
    where u.shop_id = p_shop and u.uid = p_uid and u.status = 'Active'
      and a.state = 'Approved' and lower(s.status) = 'active'
  ), current_round as (
    select r.round_id, r.status, r.end_time_ms, r.paused_bet_side, r.weight, r.result
    from public.rounds r
    where r.shop_id = p_shop
    order by r.created_at desc nulls last, r.round_id desc
    limit 1
  ), last_result as (
    select r.round_id, r.weight, r.result
    from public.rounds r
    where r.shop_id = p_shop and r.status = 'Ended'
    order by r.created_at desc nulls last, r.round_id desc
    limit 1
  ), totals as (
    select
      coalesce(sum(b.amount) filter (where b.bet_type = 'คู่'), 0) as even,
      coalesce(sum(b.amount) filter (where b.bet_type = 'คี่'), 0) as odd,
      coalesce(sum(b.amount), 0) as total,
      count(distinct case when b.play_mode = 'table' and b.table_no is not null and b.table_no <> '-'
        then 'table:' || b.table_no else 'bet:' || b.bet_id::text end)
        filter (where b.bet_type = 'คู่') as even_count,
      count(distinct case when b.play_mode = 'table' and b.table_no is not null and b.table_no <> '-'
        then 'table:' || b.table_no else 'bet:' || b.bet_id::text end)
        filter (where b.bet_type = 'คี่') as odd_count
    from public.bets b join current_round r on r.round_id = b.round_id
    where b.shop_id = p_shop and b.status is distinct from 'Cancelled'
  )
  select jsonb_build_object(
    'credit', greatest(0, coalesce(allowed.credit_balance, 0) - allowed.pending),
    'wallet_pending', allowed.pending,
    'table_credit', (select coalesce(t.credit, 0) from public.tables t
      where t.shop_id = p_shop and t.table_no = p_table),
    'round', (select to_jsonb(r) from current_round r),
    'last_result', (select to_jsonb(r) from last_result r),
    'daily_results', case when p_results then (
      select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at desc, r.round_id desc), '[]'::jsonb)
      from (
        select round_id, weight, result, created_at
        from public.rounds
        where shop_id = p_shop and status = 'Ended'
          and created_at >= ((public.shop_accounting_day(now()) + time '06:00') at time zone 'Asia/Bangkok')
          and created_at < ((public.shop_accounting_day(now()) + 1 + time '06:00') at time zone 'Asia/Bangkok')
      ) r
    ) else null end,
    'totals', (select to_jsonb(t) from totals t)
  )
  from allowed;
$$;


create function public.daily_cashier_wallet_summary(p_shop text, p_day date)
returns jsonb language sql stable set search_path = '' as $$
  with bounds as (
    select (p_day + time '06:00') at time zone 'Asia/Bangkok' as starts,
           (p_day + 1 + time '06:00') at time zone 'Asia/Bangkok' as ends
  ), queued as (
    select q.uid, sum(q.amount) as held,
           coalesce(sum(q.amount) filter (where q.created_at >= starts and q.created_at < ends), 0) as held_day
    from public.topup_requests q cross join bounds
    where q.shop_id = p_shop and q.type = 'ถอนเงิน' and q.status = 'Pending'
    group by q.uid
  ), balances as (
    select coalesce(sum(greatest(0, coalesce(u.credit_balance,0) - coalesce(q.held,0)))
             filter (where u.role is distinct from 'Backer'), 0) as available,
           coalesce(sum(q.held) filter (where u.role is distinct from 'Backer'), 0) as held,
           coalesce(sum(q.held_day) filter (where u.role is distinct from 'Backer'), 0) as held_day,
           coalesce(sum(u.commission_balance),0) as bonus
    from public.users u left join queued q on q.uid = u.uid
    where u.shop_id = p_shop
  ), movements as (
    select coalesce(sum(t.amount) filter (where t.type = 'deposit'), 0) as credited,
           coalesce(sum(t.amount) filter (where t.type = 'withdraw'), 0) as paid
    from public.transactions t cross join bounds
    where t.shop_id = p_shop and t.target_type = 'user' and t.cash_table_no is null
      and t.created_at >= starts and t.created_at < ends
  )
  select to_jsonb(balances) || to_jsonb(movements) from balances cross join movements;
$$;
revoke all on function public.daily_cashier_wallet_summary(text,date) from public,anon,authenticated;
grant execute on function public.daily_cashier_wallet_summary(text,date) to service_role;

commit;
