begin;

alter table public.users add column wallet_round_limit numeric
  check (wallet_round_limit between 100 and 999999900 and mod(wallet_round_limit, 100) = 0);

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
  if coalesce(player.credit_balance, 0) < p_amount then
    return jsonb_build_object('code', 'CREDIT_INSUFFICIENT');
  end if;
  insert into public.bets (bet_id, shop_id, round_id, uid, table_no, bet_type, amount, status, play_mode, payout)
    values (p_id, p_shop, p_round, p_uid, '-', p_type, p_amount, 'Active', 'private', 0);
  update public.users set credit_balance = credit_balance - p_amount where shop_id = p_shop and uid = p_uid;
  return jsonb_build_object('code', 'PLACED', 'bet_id', p_id);
end;
$bet$;

commit;
