begin;

create function public.cash_table_history(p_shop text, p_table text, p_day date)
returns jsonb language sql stable set search_path = '' as $$
  with desks as (
    select d.table_no, d.table_name
    from public.tables root
    join public.tables d on d.shop_id = root.shop_id
      and (d.table_no = root.table_no or d.parent_table_no = root.table_no)
    where root.shop_id = p_shop and root.table_no = p_table and root.parent_table_no is null
  ), bounds as (
    select (p_day::timestamp + interval '6 hours') at time zone 'Asia/Bangkok' as starts_at,
      ((p_day + 1)::timestamp + interval '6 hours') at time zone 'Asia/Bangkok' as ends_at
  ), entries as (
    select coalesce(r.settled_at, r.created_at) as happened_at, b.bet_id::text as entry_id,
      d.table_no, d.table_name, 'result' as kind, b.round_id, r.result, r.weight, b.bet_type,
      b.status as bet_status, b.amount, coalesce(b.payout, 0) as payout,
      case b.status when 'Cancelled' then 0 else coalesce(b.payout, 0) - b.amount end as net,
      null::text as staff_name
    from desks d
    join public.bets b on b.shop_id = p_shop and b.table_no = d.table_no
    join public.rounds r on r.shop_id = b.shop_id and r.round_id = b.round_id
    cross join bounds w
    where b.cash_table and r.status = 'Ended' and b.status in ('Win', 'Lose', 'Cancelled')
      and coalesce(r.settled_at, r.created_at) >= w.starts_at
      and coalesce(r.settled_at, r.created_at) < w.ends_at
    union all
    select t.created_at, t.id::text, d.table_no, d.table_name, t.type,
      null, null, null, null, null, t.amount, null, null, t.admin_name
    from desks d
    join public.transactions t on t.shop_id = p_shop and t.cash_table_no = d.table_no
    cross join bounds w
    where t.type in ('deposit', 'withdraw')
      and t.created_at >= w.starts_at and t.created_at < w.ends_at
  )
  select coalesce(jsonb_agg(to_jsonb(e) order by e.happened_at desc, e.kind, e.entry_id), '[]'::jsonb)
  from entries e;
$$;

revoke execute on function public.cash_table_history(text,text,date) from public, anon, authenticated;
grant execute on function public.cash_table_history(text,text,date) to service_role;

commit;
