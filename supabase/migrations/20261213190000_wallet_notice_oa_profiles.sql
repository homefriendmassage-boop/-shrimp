begin;
drop function public.claim_shop_staff_wallet_notices();
create function public.claim_shop_staff_wallet_notices()
returns table(request_id bigint,kind text,retry_key uuid,shop_id text,member_id text,request_type text,
  recipient text,line_token text,admin_liff text,amount numeric,requested_at timestamptz,display_name text,profile_pic text)
language sql security definer set search_path='' as $$
  with due as (
    select n.request_id,n.kind,r.shop_id,r.member_id,r.type,r.amount,r.created_at,
      coalesce(nullif(btrim(r.display_name),''),nullif(btrim(u.display_name),''),nullif(btrim(a.display_name),'')) as display_name,
      coalesce(nullif(btrim(u.profile_pic),''),a.profile_pic) as profile_pic,
      case when n.kind='staff' and s.admin_group_id~'^C[0-9a-fA-F]{32}$' then s.admin_group_id
        else s.membership_notice_recipient_uid end as recipient,
      nullif(btrim(s.line_oa_token),'') as token,s.liff_id_admin
    from public.shop_staff_wallet_notices n
    join public.topup_requests r on r.id=n.request_id and r.status='Pending'
    left join public.users u on u.shop_id=r.shop_id and u.uid=r.uid
    left join public.membership_applications a on a.shop_id=r.shop_id and a.line_uid=r.uid
    join public.shops t on t.shop_id=r.shop_id
    join public.shop_oa_runtime s on s.shop_id=r.shop_id and lower(s.status)='active'
    where n.sent_at is null and n.attempts<12 and n.next_attempt_at<=now()
      and (n.first_attempt_at is null or n.first_attempt_at>now()-interval '23 hours')
      and s.line_notifications_enabled is distinct from false
      and nullif(btrim(s.line_oa_token),'') is not null
      and ((n.kind='staff' and (s.admin_group_id~'^C[0-9a-fA-F]{32}$'
        or s.membership_notice_recipient_uid~'^U[0-9a-fA-F]{32}$'))
        or (n.kind='overdue' and s.membership_notice_recipient_uid~'^U[0-9a-fA-F]{32}$'
          and public.wallet_notice_deadline(r.created_at,t.wallet_notice_open,t.wallet_notice_close)<=now()))
    order by n.next_attempt_at,n.request_id,n.kind limit 12
    for update of n skip locked
  )
  update public.shop_staff_wallet_notices n
  set attempts=n.attempts+1,first_attempt_at=coalesce(n.first_attempt_at,now()),
      next_attempt_at=now()+least(n.attempts+1,12)*interval '5 minutes'
  from due d where n.request_id=d.request_id and n.kind=d.kind
  returning n.request_id,n.kind,n.retry_key,d.shop_id,d.member_id,d.type,d.recipient,d.token,d.liff_id_admin,d.amount,d.created_at,d.display_name,d.profile_pic
$$;

revoke all on function public.claim_shop_staff_wallet_notices() from public,anon,authenticated;
grant execute on function public.claim_shop_staff_wallet_notices() to service_role;
commit;
