create or replace function public.daily_round_coverage_report(p_shop text,p_day date)
returns jsonb language sql stable set search_path='' as $$
  with bounds as (
    select (p_day+time '06:00') at time zone 'Asia/Bangkok' as starts,
      (p_day+1+time '06:00') at time zone 'Asia/Bangkok' as ends
  ), round_bills as (
    select b.*,case when b.cash_table or b.play_mode='table' then 'table' else 'wallet' end as channel
    from public.rounds r join public.bets b using (shop_id,round_id) cross join bounds
    where r.shop_id=p_shop and r.settled_at>=starts and r.settled_at<ends and b.status in ('Win','Lose')
  ), payouts as (
    select b.channel,sum(b.amount) as stake,sum(payout) as payout,count(*) as bills,
      sum(matched_water_fee) as matched_fee,sum(coverage_water_fee) as player_fee,
      sum(coalesce(c.amount,0)) as referral
    from round_bills b left join public.referral_commission_credits c using (shop_id,bet_id)
    group by b.channel
  ), allocated as (
    select a.*,coalesce(u.display_name,u.member_id,a.recipient) as name,
      sum(b.amount) as exposure,sum(b.amount) filter (where b.channel='wallet') as wallet_exposure
    from shop_finance_private.coverage_allocations a join round_bills b using (shop_id,round_id)
    left join public.users u on u.shop_id=a.shop_id and u.uid=a.recipient
    where a.settled_at is not null and b.bet_type<>a.covered_side
    group by a.shop_id,a.round_id,a.recipient,u.display_name,u.member_id
  ), split as (
    select a.round_id,a.recipient,a.name,c.channel,
      case when c.channel='wallet' then share.amount else a.amount-share.amount end as amount,
      case when c.channel='wallet' then share.fee else a.fee-share.fee end as fee,
      case when c.channel='wallet' then share.pnl else a.pnl-share.pnl end as pnl
    from allocated a cross join (values ('wallet'),('table')) c(channel)
    cross join lateral (
      select round(a.amount*coalesce(a.wallet_exposure,0)/a.exposure,2) as amount,
        round(a.fee*coalesce(a.wallet_exposure,0)/a.exposure,2) as fee,
        round(a.pnl*coalesce(a.wallet_exposure,0)/a.exposure,2) as pnl
    ) share
  ), recipients as (
    select channel,recipient,case when recipient='' then 'ร้าน' else name end as name,
      sum(amount) as covered,sum(fee) as fee,sum(pnl) as pnl,
      sum(case when pnl + fee>0 then pnl+fee else 0 end) as won,
      sum(case when pnl<0 then -pnl else 0 end) as lost
    from split where amount<>0 or fee<>0 or pnl<>0 group by channel,recipient,name
  ), report as (
    select d.channel,coalesce(p.stake,0) as stake,coalesce(p.payout,0) as payout,coalesce(p.bills,0) as bills,
      coalesce(p.matched_fee,0) as matched_fee,
      coalesce(p.player_fee,0)+coalesce(sum(r.fee),0) as coverage_fee,
      coalesce(p.referral,0) as referral,
      coalesce(p.matched_fee,0)+coalesce(p.player_fee,0)+coalesce(sum(r.fee),0)-coalesce(p.referral,0) as net_fee,
      coalesce(jsonb_agg(to_jsonb(r)-'channel' order by r.recipient) filter (where r.recipient is not null),'[]') as recipients
    from (values ('wallet'),('table')) d(channel) left join payouts p using (channel) left join recipients r using (channel)
    group by d.channel,p.stake,p.payout,p.bills,p.matched_fee,p.player_fee,p.referral
  )
  , round_payouts as (
    select b.round_id,b.channel,sum(b.amount) as stake,
      coalesce(sum(b.matched_water_fee),0)+coalesce(sum(b.coverage_water_fee),0)
        -coalesce(sum(c.amount),0) as fee
    from round_bills b left join public.referral_commission_credits c using (shop_id,bet_id)
    group by b.round_id,b.channel
  ), round_coverage as (
    select round_id,channel,sum(fee) as fee from split group by round_id,channel
  ), round_report as (
    select p.round_id,
      coalesce(sum(p.stake) filter (where p.channel='wallet'),0) as wallet_stake,
      coalesce(sum(p.fee+coalesce(c.fee,0)) filter (where p.channel='wallet'),0) as wallet_fee,
      coalesce(sum(p.stake) filter (where p.channel='table'),0) as table_stake,
      coalesce(sum(p.fee+coalesce(c.fee,0)) filter (where p.channel='table'),0) as table_fee
    from round_payouts p left join round_coverage c using (round_id,channel)
    group by p.round_id
  ), posted_payments as (
    select md5(p_shop||':'||e.id::text||':'||a.table_no)::uuid as cash_entry_id,e.method
    from shop_finance_private.table_payment_entries e cross join bounds
    cross join lateral jsonb_to_recordset(e.allocations) as a(table_no text)
    where e.shop_id=p_shop and e.status='posted' and e.reviewed_at>=starts and e.reviewed_at<ends
  ), table_movements as (
    select t.type,t.amount,coalesce(p.method,'unknown') as method
    from public.transactions t cross join bounds left join posted_payments p using (cash_entry_id)
    where t.shop_id=p_shop and t.cash_table_no is not null
      and t.created_at>=starts and t.created_at<ends and t.type in ('deposit','withdraw')
  ), handover as (
    select coalesce(sum(amount) filter (where method='cash' and type='deposit'),0) as cash_in,
      coalesce(sum(amount) filter (where method='cash' and type='withdraw'),0) as cash_out,
      coalesce(sum(amount) filter (where method='transfer' and type='deposit'),0) as transfer_in,
      coalesce(sum(amount) filter (where method='transfer' and type='withdraw'),0) as transfer_out,
      coalesce(sum(amount) filter (where method='advance' and type='withdraw'),0) as staff_advance,
      coalesce(sum(amount) filter (where method='unknown' and type='deposit'),0) as unknown_in,
      coalesce(sum(amount) filter (where method='unknown' and type='withdraw'),0) as unknown_out,
      (select coalesce(sum(w.amount),0) from public.wallet_slip_credits w cross join bounds
        where w.shop_id=p_shop and w.credited_at>=starts and w.credited_at<ends) as verified_wallet_topups
    from table_movements
  )
  select jsonb_build_object('channels',jsonb_object_agg(channel,to_jsonb(report)-'channel'),
    'total_net_fee',sum(net_fee),'settled_bills',sum(bills),
    'rounds',(select coalesce(jsonb_agg(to_jsonb(rr) order by r.settled_at,rr.round_id),'[]')
      from round_report rr join public.rounds r on r.shop_id=p_shop and r.round_id=rr.round_id),
    'handover',(select to_jsonb(h) from handover h)) from report;
$$;
revoke all on function public.daily_round_coverage_report(text,date) from public,anon,authenticated;
grant execute on function public.daily_round_coverage_report(text,date) to service_role;
