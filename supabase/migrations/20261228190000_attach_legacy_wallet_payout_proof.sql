begin;

create or replace function public.record_wallet_payout(p_shop text, p_request text, p_staff text, p_slip text)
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
  elsif item.status is distinct from 'Approved' then
    return jsonb_build_object('code','REQUEST_NOT_PENDING');
  elsif item.payout_slip_path is null then
    -- Historical approvals have already been booked. Attach evidence only.
    if p_slip is null or not starts_with(p_slip, p_shop || '/wallet-payouts/' || p_request || '/')
    then return jsonb_build_object('code','WALLET_PAYOUT_SLIP_REQUIRED'); end if;
    update public.topup_requests set payout_slip_path = p_slip,
      payout_line_retry_key = coalesce(payout_line_retry_key, gen_random_uuid())
      where id = item.id and shop_id = p_shop returning * into item;
  end if;

  return jsonb_build_object('code','APPROVED','uid',item.uid,'amount',item.amount,
    'slip_path',item.payout_slip_path,'retry_key',item.payout_line_retry_key,
    'notified_at',item.payout_notified_at);
end;
$$;

commit;
