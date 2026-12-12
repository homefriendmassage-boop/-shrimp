begin;
alter table public.shops
  add column wallet_notice_open time,
  add column wallet_notice_close time,
  add check ((wallet_notice_open is null and wallet_notice_close is null)
    or (wallet_notice_open is not null and wallet_notice_close is not null and wallet_notice_open<>wallet_notice_close
    and (wallet_notice_close-wallet_notice_open
      + case when wallet_notice_close<wallet_notice_open then interval '24 hours' else interval '0' end)>=interval '30 minutes'));

create table public.shop_staff_wallet_notices (
  request_id bigint not null references public.topup_requests(id) on delete cascade,
  kind text not null check(kind in ('staff','overdue')),
  retry_key uuid not null default gen_random_uuid(),
  next_attempt_at timestamptz not null default now(),
  first_attempt_at timestamptz,
  sent_at timestamptz,
  attempts integer not null default 0,
  primary key(request_id,kind)
);
alter table public.shop_staff_wallet_notices enable row level security;
revoke all on public.shop_staff_wallet_notices from public,anon,authenticated;
grant update (sent_at) on public.shop_staff_wallet_notices to service_role;
grant select (request_id,kind,retry_key) on public.shop_staff_wallet_notices to service_role;
create index shop_staff_wallet_notices_due on public.shop_staff_wallet_notices(next_attempt_at)
  where sent_at is null and attempts<12;

create function public.wallet_notice_deadline(p_created timestamptz,p_open time,p_close time)
returns timestamptz language sql immutable set search_path='' as $$
  with local_time as (select p_created at time zone 'Asia/Bangkok' as value),
  shifts as (
    select (value::date+offset_day)+p_open as opens,
      (value::date+offset_day+case when p_close<p_open then 1 else 0 end)+p_close as closes,value
    from local_time cross join generate_series(-1,3) offset_day
  ), eligible as (
    select greatest(opens,value) as starts, closes
    from shifts where closes>greatest(opens,value)
  ), minutes as (
    select starts,coalesce(sum(closes-starts) over (order by starts rows between unbounded preceding and 1 preceding),interval '0') as prior,
      sum(closes-starts) over (order by starts) as total
    from eligible
  )
  select case when p_open is null or p_close is null then p_created+interval '30 minutes'
    else (select (starts+interval '30 minutes'-prior) at time zone 'Asia/Bangkok'
      from minutes where total>=interval '30 minutes' order by starts limit 1) end
$$;

create function public.queue_shop_staff_wallet_notice()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.status='Pending' and new.type in ('ฝากเงิน','ถอนเงิน','ถอนโบนัส') then
    insert into public.shop_staff_wallet_notices(request_id,kind) values(new.id,'staff') on conflict do nothing;
    if new.type in ('ถอนเงิน','ถอนโบนัส') then
      insert into public.shop_staff_wallet_notices(request_id,kind,next_attempt_at)
        values(new.id,'overdue',coalesce(new.created_at,clock_timestamp())+interval '30 minutes') on conflict do nothing;
    end if;
  end if;
  return new;
end $$;
create trigger queue_shop_staff_wallet_notice after insert on public.topup_requests
  for each row execute function public.queue_shop_staff_wallet_notice();

create function public.claim_shop_staff_wallet_notices()
returns table(request_id bigint,kind text,retry_key uuid,shop_id text,member_id text,request_type text,
  recipient text,line_token text,admin_liff text)
language sql security definer set search_path='' as $$
  with due as (
    select n.request_id,n.kind,r.shop_id,r.member_id,r.type,
      case when n.kind='staff' and s.admin_group_id~'^C[0-9a-fA-F]{32}$' then s.admin_group_id
        else s.membership_notice_recipient_uid end as recipient,
      nullif(btrim(s.line_oa_token),'') as token,s.liff_id_admin
    from public.shop_staff_wallet_notices n
    join public.topup_requests r on r.id=n.request_id and r.status='Pending'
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
  returning n.request_id,n.kind,n.retry_key,d.shop_id,d.member_id,d.type,d.recipient,d.token,d.liff_id_admin
$$;

create function public.schedule_shop_staff_wallet_notices(p_endpoint text)
returns bigint language plpgsql set search_path='' as $$
begin
  if p_endpoint is null or p_endpoint !~ '^https://[a-z0-9]+\.supabase\.co/functions/v1/admin-api$' then
    raise exception 'Invalid worker endpoint';
  end if;
  if not exists(select 1 from vault.secrets where name='shop_rich_menu_worker') then
    perform vault.create_secret(replace(gen_random_uuid()::text || gen_random_uuid()::text,'-',''),'shop_rich_menu_worker');
  end if;
  return cron.schedule('shop-staff-wallet-notices','* * * * *',format(
    'select net.http_post(url := %L, headers := jsonb_build_object(''Content-Type'',''application/json'',''Authorization'',''Bearer '' || (select decrypted_secret from vault.decrypted_secrets where name = ''shop_rich_menu_worker'')), body := ''{"action":"staff_wallet_notice_worker"}''::jsonb, timeout_milliseconds := 25000)',
    p_endpoint));
end $$;
revoke all on function public.wallet_notice_deadline(timestamptz,time,time),
  public.queue_shop_staff_wallet_notice(),public.claim_shop_staff_wallet_notices(),
  public.schedule_shop_staff_wallet_notices(text) from public,anon,authenticated,service_role;
grant execute on function public.claim_shop_staff_wallet_notices() to service_role;
commit;
