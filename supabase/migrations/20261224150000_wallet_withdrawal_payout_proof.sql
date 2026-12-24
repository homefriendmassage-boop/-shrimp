begin;

alter table public.topup_requests
  add column payout_slip_path text,
  add column payout_line_retry_key uuid,
  add column payout_notified_at timestamptz;

create function public.require_wallet_payout_proof()
returns trigger language plpgsql set search_path = '' as $$
begin
  if old.status = 'Pending' and new.status = 'Approved' and old.type = 'ถอนเงิน'
    and (new.payout_slip_path is null or new.payout_line_retry_key is null)
  then raise exception 'WALLET_PAYOUT_SLIP_REQUIRED'; end if;
  return new;
end;
$$;

create trigger require_wallet_payout_proof
before update of status on public.topup_requests
for each row execute function public.require_wallet_payout_proof();

create function public.record_wallet_payout(p_shop text, p_request text, p_staff text, p_slip text)
returns jsonb language plpgsql set search_path = '' as $$
declare
  item public.topup_requests%rowtype;
  approval jsonb;
begin
  if not exists (
    select 1 from public.users u join public.shops s using (shop_id)
    where u.shop_id = p_shop and u.uid = p_staff and u.status = 'Active'
      and lower(s.status) = 'active' and u.role in ('Admin','Superadmin','Operator')
  ) then return jsonb_build_object('code', 'ADMIN_REQUIRED'); end if;

  select * into item from public.topup_requests
    where shop_id = p_shop and id::text = p_request and type = 'ถอนเงิน' for update;
  if not found then return jsonb_build_object('code','REQUEST_NOT_PENDING'); end if;

  if item.status = 'Pending' then
    if p_slip is null or not starts_with(p_slip, p_shop || '/wallet-payouts/' || p_request || '/')
    then return jsonb_build_object('code','WALLET_PAYOUT_SLIP_REQUIRED'); end if;

    update public.topup_requests set payout_slip_path = p_slip, payout_line_retry_key = gen_random_uuid()
      where id = item.id and shop_id = p_shop;
    approval := public.approve_wallet_withdrawal(p_shop, p_request, p_staff);
    if approval->>'code' is distinct from 'APPROVED' then
      update public.topup_requests set payout_slip_path = null, payout_line_retry_key = null
        where id = item.id and shop_id = p_shop;
      return approval;
    end if;
    select * into item from public.topup_requests where id = item.id and shop_id = p_shop;
  elsif item.status is distinct from 'Approved' or item.payout_slip_path is null
    then return jsonb_build_object('code','REQUEST_NOT_PENDING');
  end if;

  return jsonb_build_object('code','APPROVED','uid',item.uid,'amount',item.amount,
    'slip_path',item.payout_slip_path,'retry_key',item.payout_line_retry_key,
    'notified_at',item.payout_notified_at);
end;
$$;

revoke all on function public.record_wallet_payout(text,text,text,text) from public, anon, authenticated;
grant execute on function public.record_wallet_payout(text,text,text,text) to service_role;

commit;
