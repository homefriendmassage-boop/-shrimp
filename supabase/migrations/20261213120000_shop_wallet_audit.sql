create function public.read_shop_wallet_audit(p_shop text,p_member text default null,p_offset integer default 0)
returns jsonb language sql stable set search_path='' as $$
  with balances as materialized (
    select u.uid,u.member_id,u.role,u.status,u.credit_balance
    from public.users u
    where u.shop_id=p_shop and u.role is distinct from 'Backer' and u.credit_balance>0
  ), page as (
    select * from balances
    where p_member is null or member_id=p_member
    order by credit_balance desc,member_id,uid limit 30 offset greatest(0,p_offset)
  )
  select jsonb_build_object(
    'as_of',statement_timestamp(),
    'total',coalesce((select sum(credit_balance) from balances),0),
    'count',(select count(*) from balances),
    'accounts',coalesce((
      select jsonb_agg(jsonb_build_object(
        'member_id',w.member_id,'role',w.role,'status',w.status,'balance',w.credit_balance,
        'movements',case when p_member is not null then (
          select coalesce(jsonb_agg(to_jsonb(t) order by t.created_at desc),'[]'::jsonb)
          from (
            select t.created_at,t.type,t.amount
            from public.transactions t
            where t.shop_id=p_shop and t.target_type='user' and t.cash_table_no is null
              and t.target_id in (w.member_id,w.uid) and t.type in ('deposit','withdraw')
            order by t.created_at desc limit 10
          ) t
        ) end,
        'slips',case when p_member is not null then (
          select coalesce(jsonb_agg(to_jsonb(c) order by c.credited_at desc),'[]'::jsonb)
          from (
            select c.credited_at,c.amount from public.wallet_slip_credits c
            where c.shop_id=p_shop and c.uid=w.uid order by c.credited_at desc limit 10
          ) c
        ) end
      ) order by w.credit_balance desc,w.member_id,w.uid) from page w
    ),'[]'::jsonb)
  )
$$;
revoke all on function public.read_shop_wallet_audit(text,text,integer) from public,anon,authenticated;
grant execute on function public.read_shop_wallet_audit(text,text,integer) to service_role;
