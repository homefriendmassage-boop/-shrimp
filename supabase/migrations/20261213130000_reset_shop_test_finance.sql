create table shop_finance_private.reset_slip_fingerprints (
  fingerprint text primary key
);
revoke all on shop_finance_private.reset_slip_fingerprints from public,anon,authenticated;

create function shop_finance_private.reject_reset_slip_reuse()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if exists (
    select 1 from shop_finance_private.reset_slip_fingerprints
    where fingerprint=encode(sha256(convert_to(new.transaction_ref,'UTF8')),'hex')
  ) then
    raise unique_violation using message='Slip already used';
  end if;
  return new;
end $$;

create trigger reject_reset_slip_reuse
before insert or update of transaction_ref on public.slip_verifications
for each row execute function shop_finance_private.reject_reset_slip_reuse();

create trigger reject_reset_slip_reuse
before insert or update of transaction_ref on public.platform_billing_orders
for each row execute function shop_finance_private.reject_reset_slip_reuse();

create function public.reset_shop_test_finance(p_shop text,p_confirmation text)
returns text language plpgsql security definer set search_path='' as $$
declare
  shop_status text;
begin
  if p_shop is null or p_shop !~ '^SHOP_[0-9]{3,24}$' or p_confirmation is distinct from p_shop then
    return 'RESET_CONFIRMATION_INVALID';
  end if;

  -- A closed shop accepts no new player operations. The short write locks also
  -- prevent a request already in flight from racing the transactional reset.
  lock table public.users, public.tables, public.topup_requests, public.wallet_withdrawal_confirmations,
    public.wallet_slip_credits, public.slip_verifications, public.platform_billing_orders, public.bets, public.rounds, public.transactions,
    public.referral_commission_credits, public.backer_logs, public.cash_table_bet_corrections,
    public.round_notice_batches, shop_finance_private.coverage_allocations, shop_finance_private.coverage_funds,
    shop_finance_private.coverage_wallet_movements, shop_finance_private.banker_payout_requests,
    shop_finance_private.bonus_withdrawals, shop_finance_private.promoter_team_months,
    shop_finance_private.player_referral_days, shop_finance_private.promoter_team_referrals,
    shop_finance_private.promoter_no_credit_bills, shop_finance_private.promoter_exits,
    shop_finance_private.table_guest_scans in share row exclusive mode nowait;

  select status into shop_status from public.shops where shop_id=p_shop for update nowait;
  if not found then return 'SHOP_NOT_AVAILABLE'; end if;
  if lower(shop_status) is distinct from 'inactive' then return 'RESET_CLOSE_SHOP_FIRST'; end if;
  if exists(select 1 from public.rounds where shop_id=p_shop and status is distinct from 'Ended')
    or exists(select 1 from public.bets where shop_id=p_shop and status='Active') then
    return 'RESET_ROUND_PENDING';
  end if;
  if exists(select 1 from public.topup_requests where shop_id=p_shop and status='Pending') then
    return 'RESET_WALLET_PENDING';
  end if;

  delete from public.round_notice_batches where shop_id=p_shop;
  delete from public.cash_table_bet_corrections where shop_id=p_shop;
  delete from shop_finance_private.coverage_allocations where shop_id=p_shop;
  delete from shop_finance_private.coverage_funds where shop_id=p_shop;
  delete from shop_finance_private.coverage_wallet_movements where shop_id=p_shop;
  delete from shop_finance_private.banker_payout_requests where shop_id=p_shop;
  delete from public.backer_logs where shop_id=p_shop;
  delete from public.referral_commission_credits where shop_id=p_shop;
  delete from shop_finance_private.promoter_no_credit_bills where shop_id=p_shop;
  delete from shop_finance_private.promoter_team_months where shop_id=p_shop;
  delete from shop_finance_private.player_referral_days where shop_id=p_shop;
  delete from shop_finance_private.promoter_team_referrals where shop_id=p_shop;
  update shop_finance_private.promoter_exits set transfers='{}'::jsonb where shop_id=p_shop;
  delete from public.bets where shop_id=p_shop;
  delete from public.rounds where shop_id=p_shop;

  update public.topup_requests set withdrawal_confirmation_id=null where shop_id=p_shop;
  delete from public.wallet_withdrawal_confirmations where shop_id=p_shop;
  delete from shop_finance_private.bonus_withdrawals where shop_id=p_shop;
  delete from public.topup_requests where shop_id=p_shop;
  delete from public.wallet_slip_credits where shop_id=p_shop;
  -- Keep only one-way fingerprints to prevent resubmission of used bank slips.
  insert into shop_finance_private.reset_slip_fingerprints(fingerprint)
  select encode(sha256(convert_to(transaction_ref,'UTF8')),'hex')
  from public.slip_verifications where shop_id=p_shop and transaction_ref is not null
  on conflict do nothing;
  delete from public.slip_verifications where shop_id=p_shop;
  delete from public.transactions where shop_id=p_shop;
  delete from shop_finance_private.table_guest_scans where shop_id=p_shop;

  update public.users set credit_balance=0, commission_balance=0, total_deposit=0,
    backer_wallet=0, last_wallet_topup_at=null where shop_id=p_shop;
  update public.tables set credit=0, guest_uid=null, guest_scan_day=null,
    qr_generation=gen_random_uuid() where shop_id=p_shop;
  delete from public.tables where shop_id=p_shop and parent_table_no is not null;
  return 'RESET';
exception when lock_not_available then
  return 'RESET_BUSY';
end $$;
revoke all on function public.reset_shop_test_finance(text,text) from public,anon,authenticated;
grant execute on function public.reset_shop_test_finance(text,text) to service_role;
