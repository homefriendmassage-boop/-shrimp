create role anon; create role authenticated; create role service_role;
create schema shop_finance_private;
create table public.shops(shop_id text primary key,status text);
create table public.users(shop_id text, credit_balance int, commission_balance int, total_deposit int, backer_wallet int, last_wallet_topup_at timestamptz);
create table public.tables(shop_id text, credit int, guest_uid text, guest_scan_day date, qr_generation uuid, parent_table_no text);
create table public.topup_requests(shop_id text, id int primary key, status text, withdrawal_confirmation_id int);
create table public.wallet_withdrawal_confirmations(shop_id text, id int primary key, request_id int references public.topup_requests);
create table public.wallet_slip_credits(shop_id text);
create table public.slip_verifications(shop_id text, transaction_ref text);
create table public.platform_billing_orders(shop_id text, transaction_ref text);
create table public.bets(shop_id text, status text);
create table public.rounds(shop_id text, status text);
create table public.transactions(shop_id text);
create table public.referral_commission_credits(shop_id text);
create table public.backer_logs(shop_id text);
create table public.cash_table_bet_corrections(shop_id text);
create table public.round_notice_batches(shop_id text);
create table shop_finance_private.coverage_allocations(shop_id text);
create table shop_finance_private.coverage_funds(shop_id text);
create table shop_finance_private.coverage_wallet_movements(shop_id text);
create table shop_finance_private.banker_payout_requests(shop_id text);
create table shop_finance_private.bonus_withdrawals(shop_id text);
create table shop_finance_private.promoter_team_months(shop_id text);
create table shop_finance_private.player_referral_days(shop_id text);
create table shop_finance_private.promoter_team_referrals(shop_id text);
create table shop_finance_private.promoter_no_credit_bills(shop_id text);
create table shop_finance_private.promoter_exits(shop_id text, transfers jsonb);
create table shop_finance_private.table_guest_scans(shop_id text);
alter table public.topup_requests add foreign key(withdrawal_confirmation_id) references public.wallet_withdrawal_confirmations;
\ir ../supabase/migrations/20261213130000_reset_shop_test_finance.sql
insert into public.shops values ('SHOP_005','active'), ('SHOP_006','inactive');
insert into public.users values ('SHOP_005',5000,100,5000,100,now()), ('SHOP_006',50,0,50,0,now());
insert into public.slip_verifications values ('SHOP_005','test-sample');
insert into public.topup_requests values ('SHOP_005',1,'Pending',null);
insert into public.wallet_withdrawal_confirmations values ('SHOP_005',2,1);
update public.topup_requests set withdrawal_confirmation_id=2;
do $$
begin
  if public.reset_shop_test_finance('SHOP_005','SHOP_006') <> 'RESET_CONFIRMATION_INVALID' then raise exception 'Wrong confirmation allowed'; end if;
  if public.reset_shop_test_finance('SHOP_005','SHOP_005') <> 'RESET_CLOSE_SHOP_FIRST' then raise exception 'Active shop allowed'; end if;
  update public.shops set status='inactive' where shop_id='SHOP_005';
  if public.reset_shop_test_finance('SHOP_005','SHOP_005') <> 'RESET_WALLET_PENDING' then raise exception 'Pending request allowed'; end if;
  update public.topup_requests set status='Approved';
  if public.reset_shop_test_finance('SHOP_005','SHOP_005') <> 'RESET' then raise exception 'Reset failed'; end if;
  if (select credit_balance from public.users where shop_id='SHOP_005') is distinct from 0
    or (select credit_balance from public.users where shop_id='SHOP_006') is distinct from 50
    or exists(select from public.topup_requests)
    or exists(select from public.slip_verifications) then raise exception 'Incorrect reset scope'; end if;
  begin
    insert into public.slip_verifications values ('SHOP_005','test-sample');
    raise exception 'Duplicate slip allowed';
  exception when unique_violation then null;
  end;
end $$;

\ir ../supabase/migrations/20261213140000_reset_pending_test_finance.sql
insert into public.rounds values ('SHOP_005','Open'), ('SHOP_006','Open');
insert into public.bets values ('SHOP_005','Active'), ('SHOP_006','Active');
insert into public.topup_requests values ('SHOP_005',3,'Pending',null);
do $$
begin
  if public.reset_shop_test_finance('SHOP_005',null,true)->'pending'
    is distinct from '{"rounds":1,"bills":1,"wallet":1}'::jsonb then
    raise exception 'Preview counts incorrect';
  end if;
  if public.reset_shop_test_finance('SHOP_005','SHOP_006',false)->>'code' <> 'RESET_CONFIRMATION_INVALID' then
    raise exception 'Incorrect confirmation allowed';
  end if;
  if public.reset_shop_test_finance('SHOP_005','SHOP_005',false)->>'code' <> 'RESET' then
    raise exception 'Reset with pending items failed';
  end if;
  if exists(select from public.rounds where shop_id='SHOP_005')
    or exists(select from public.bets where shop_id='SHOP_005')
    or exists(select from public.topup_requests where shop_id='SHOP_005')
    or not exists(select from public.bets where shop_id='SHOP_006') then
    raise exception 'Pending reset scope incorrect';
  end if;
end $$;
