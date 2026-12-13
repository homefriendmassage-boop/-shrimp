create function public.read_shop_balance_report(p_shop text,p_kind text,p_member text,p_offset integer,p_summary boolean)
returns jsonb language sql stable security definer set search_path='' as $$
  with balances as materialized (
    select u.uid,u.member_id,u.role,u.status,
      case when p_kind='bonus' then u.commission_balance else u.credit_balance end as balance
    from public.users u
    where u.shop_id=p_shop and (
      (p_kind='bonus' and u.role='Promoter' and u.commission_balance>0)
      or (p_kind='wallet' and u.role is distinct from 'Backer' and u.credit_balance>0)
    )
  ), page as (
    select * from balances where p_member is null or member_id=p_member
    order by balance desc,member_id,uid
    limit case when p_summary then null else 30 end offset p_offset
  )
  select jsonb_build_object(
    'as_of',statement_timestamp(),
    'total',coalesce((select sum(balance) from balances),0),
    'count',(select count(*) from balances),
    'accounts',coalesce((
      select jsonb_agg(case when p_summary then jsonb_build_object('member_id',p.member_id,'balance',p.balance)
        else jsonb_build_object('member_id',p.member_id,'role',p.role,'status',p.status,'balance',p.balance,
          'movements',case when p_kind='bonus' and p_member is not null then (
            select coalesce(jsonb_agg(to_jsonb(m) order by m.created_at desc),'[]'::jsonb)
            from (
              select e.credited_at as created_at,e.type,e.amount
              from public.referral_wallet_entries e where e.shop_id=p_shop and e.referrer_uid=p.uid
              union all
              select coalesce(b.approved_at,r.created_at),'ถอนโบนัส · '||r.status,r.amount
              from public.topup_requests r left join shop_finance_private.bonus_withdrawals b
                on b.shop_id=r.shop_id and b.request_id=r.id
              where r.shop_id=p_shop and r.uid=p.uid and r.type='ถอนโบนัส'
              order by created_at desc limit 10
            ) m
          ) end)
        end order by p.balance desc,p.member_id,p.uid) from page p
    ),'[]'::jsonb)
  )
$$;
revoke all on function public.read_shop_balance_report(text,text,text,integer,boolean) from public,anon,authenticated;
grant execute on function public.read_shop_balance_report(text,text,text,integer,boolean) to service_role;
