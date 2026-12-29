begin;

create function public.read_staff_table_round_totals(p_shop text, p_round text)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'even', coalesce(sum(amount) filter (where bet_type = 'คู่'), 0),
    'odd', coalesce(sum(amount) filter (where bet_type = 'คี่'), 0)
  )
  from public.bets
  where shop_id = p_shop and round_id = p_round and status is distinct from 'Cancelled';
$$;

revoke all on function public.read_staff_table_round_totals(text,text) from public, anon, authenticated;
grant execute on function public.read_staff_table_round_totals(text,text) to service_role;

commit;
