begin;

alter table public.shop_payment_profiles add column manual_deposits boolean not null default false;
alter table public.topup_requests
  add column manual_slip_path text,
  add column manual_slip_hash text;
create unique index topup_requests_manual_slip_unique
  on public.topup_requests(shop_id, manual_slip_hash)
  where manual_slip_hash is not null and status <> 'Rejected';

create function public.set_shop_deposit_receiver(
  p_shop text,p_bank text,p_number text,p_name text,p_promptpay text,p_manual boolean
) returns text language plpgsql set search_path = '' as $$
declare
  saved text;
  was_manual boolean;
begin
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('deposit-receiver:' || p_shop, 0));
  select manual_deposits into was_manual from public.shop_payment_profiles
    where shop_id = p_shop for update;
  if p_manual then
    if exists (select 1 from public.platform_billing_receiver
        where (verified_bank_code=p_bank and verified_bank_number=p_number) or transfer_number=p_promptpay)
    then return 'RECEIVER_CONFLICT'; end if;
    insert into public.wallet_receiving_accounts(shop_id,bank_code,bank_number,enabled,auto_credit_from)
      values (p_shop,p_bank,p_number,false,null)
      on conflict (bank_code,bank_number) do update set enabled=false,auto_credit_from=null
      where wallet_receiving_accounts.shop_id=p_shop;
    if not found then return 'RECEIVER_CONFLICT'; end if;
    insert into public.shop_payment_profiles(shop_id,bank_code,bank_number,account_name,promptpay,manual_deposits)
      values (p_shop,p_bank,p_number,p_name,p_promptpay,true)
      on conflict (shop_id) do update set bank_code=excluded.bank_code,bank_number=excluded.bank_number,
        account_name=excluded.account_name,promptpay=excluded.promptpay,manual_deposits=true;
  else
    saved := public.set_shop_payment_profile(p_shop,p_bank,p_number,p_name,p_promptpay);
    if saved <> 'SAVED' then return saved; end if;
    update public.shop_payment_profiles set manual_deposits=false where shop_id=p_shop;
    if was_manual then
      update public.wallet_receiving_accounts set auto_credit_from=now()
        where shop_id=p_shop and bank_code=p_bank and bank_number=p_number;
    end if;
  end if;
  return 'SAVED';
exception when unique_violation then return 'RECEIVER_CONFLICT';
end;
$$;

create function public.queue_manual_wallet_deposit(
  p_shop text,p_uid text,p_amount numeric,p_path text,p_hash text
) returns text language plpgsql set search_path = '' as $$
declare
  member public.users%rowtype;
  prior_uid text;
begin
  if p_path is null or not starts_with(p_path,p_shop || '/' || p_uid || '/manual-')
    or p_hash is null or p_hash !~ '^[0-9a-f]{64}$'
    or p_amount is null or p_amount not between 100 and 999999999.99
    or p_amount <> round(p_amount,2) then return 'INVALID_SLIP'; end if;

  perform 1 from public.shop_payment_profiles where shop_id=p_shop and manual_deposits for share;
  if not found then return 'WALLET_MANUAL_MODE_CHANGED'; end if;

  select u.* into member from public.users u join public.shops s using (shop_id)
    where u.uid=p_uid and u.shop_id=p_shop and u.status='Active' and u.role is distinct from 'Backer'
      and lower(s.status)='active'
      and exists (select 1 from public.membership_applications a where a.shop_id=p_shop
        and a.line_uid=p_uid and a.member_id=u.member_id and a.state='Approved')
    for update of u;
  if not found then return 'PLAYER_ACCESS_REQUIRED'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_shop || ':wallet-slip:' || p_hash,0));
  if exists (select 1 from public.wallet_slip_credits where shop_id=p_shop and image_hash=p_hash)
    then return 'DUPLICATE_SLIP'; end if;

  insert into public.topup_requests(shop_id,uid,member_id,display_name,type,amount,method,fee_option,
    status,manual_slip_path,manual_slip_hash)
    values(p_shop,p_uid,member.member_id,
      regexp_replace(coalesce(nullif(member.display_name,''),member.member_id),'[<>&"'']',' ','g'),
      'ฝากเงิน',p_amount,'โอนเงิน','manual_slip','Pending',p_path,p_hash)
    on conflict (shop_id,manual_slip_hash) where manual_slip_hash is not null and status <> 'Rejected' do nothing;
  if found then return 'REVIEW_QUEUED'; end if;
  select uid into prior_uid from public.topup_requests
    where shop_id=p_shop and manual_slip_hash=p_hash and status='Pending' and amount=p_amount;
  return case when prior_uid=p_uid then 'REVIEW_ALREADY_QUEUED' else 'DUPLICATE_SLIP' end;
end;
$$;

-- Only the authenticated upload endpoint supplies a private slip path and hash.
create or replace function public.guard_legacy_wallet_transfer() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.wallet_slip_id is not null then
    if new.type is distinct from 'ฝากเงิน' or new.method is distinct from 'โอนเงิน'
        or new.status is distinct from 'Pending' or not exists (
          select 1 from public.slip_verifications v
          where v.id = new.wallet_slip_id and v.shop_id = new.shop_id and v.uid = new.uid
            and v.status = 'ReviewRequired' and v.slip_amount = new.amount
            and v.transaction_ref is not null and v.storage_path is not null
        ) then raise exception 'WALLET_REVIEW_INVALID'; end if;
  elsif new.type = 'ฝากเงิน' and new.method = 'โอนเงิน' and new.status = 'Pending' then
    if new.fee_option = 'manual_slip' and new.manual_slip_path is not null and new.manual_slip_hash is not null
      and exists (select 1 from public.shop_payment_profiles where shop_id=new.shop_id and manual_deposits)
    then return new; end if;
    if exists (select 1 from public.shop_payment_profiles where shop_id=new.shop_id and manual_deposits)
      or exists (select 1 from public.wallet_receiving_accounts a
        where a.shop_id = new.shop_id and a.enabled and a.auto_credit_from <= now())
    then raise exception 'WALLET_TRANSFER_REQUIRES_VERIFICATION'; end if;
  end if;
  return new;
end;
$$;

create function public.guard_wallet_auto_credit_mode() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  manual boolean;
begin
  select manual_deposits into manual from public.shop_payment_profiles where shop_id=new.shop_id for share;
  if manual then raise exception 'WALLET_MANUAL_MODE_CHANGED'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(new.shop_id || ':wallet-slip:' || new.image_hash,0));
  if exists (select 1 from public.topup_requests where shop_id=new.shop_id
    and manual_slip_hash=new.image_hash and status <> 'Rejected')
  then raise exception 'DUPLICATE_SLIP'; end if;
  return new;
end;
$$;

create trigger guard_wallet_auto_credit_mode
before insert on public.wallet_slip_credits
for each row execute function public.guard_wallet_auto_credit_mode();

revoke all on function public.set_shop_deposit_receiver(text,text,text,text,text,boolean),
  public.queue_manual_wallet_deposit(text,text,numeric,text,text) from public, anon, authenticated;
grant execute on function public.set_shop_deposit_receiver(text,text,text,text,text,boolean),
  public.queue_manual_wallet_deposit(text,text,numeric,text,text) to service_role;

commit;
