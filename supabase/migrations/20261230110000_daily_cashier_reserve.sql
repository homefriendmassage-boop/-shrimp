begin;

create table shop_finance_private.daily_cashier_reserves (
  shop_id text not null references public.shops(shop_id),
  accounting_day date not null,
  opening_cash numeric(11,2) not null check (opening_cash between 0 and 999999999),
  added_cash numeric(11,2) not null check (added_cash between 0 and 999999999),
  revision integer not null default 1,
  updated_by text not null,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (shop_id, accounting_day)
);

create function public.read_daily_cashier_reserve(p_shop text, p_day date)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce((
    select jsonb_build_object('cashFloat', opening_cash, 'cashAdded', added_cash, 'revision', revision)
    from shop_finance_private.daily_cashier_reserves
    where shop_id = p_shop and accounting_day = p_day
  ), jsonb_build_object('cashFloat', 0, 'cashAdded', 0, 'revision', 0));
$$;

create function public.save_daily_cashier_reserve(
  p_shop text, p_day date, p_actor text, p_opening numeric, p_added numeric, p_revision integer
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  saved shop_finance_private.daily_cashier_reserves%rowtype;
begin
  if not exists (
    select 1 from public.users where shop_id = p_shop and uid = p_actor
      and member_id = 'M0000' and status = 'Active' and role in ('Admin', 'Superadmin')
  ) then return jsonb_build_object('code', 'OWNER_REQUIRED'); end if;
  if p_day is null or p_opening is null or p_added is null or p_revision is null or p_revision < 0
    or p_opening not between 0 and 999999999 or p_added not between 0 and 999999999
    or p_opening <> round(p_opening,2) or p_added <> round(p_added,2) then
    return jsonb_build_object('code', 'CASH_RESERVE_INVALID');
  end if;
  if p_revision = 0 then
    insert into shop_finance_private.daily_cashier_reserves
      (shop_id, accounting_day, opening_cash, added_cash, updated_by)
      values (p_shop, p_day, p_opening, p_added, p_actor)
      on conflict do nothing returning * into saved;
  else
    update shop_finance_private.daily_cashier_reserves
    set opening_cash = p_opening, added_cash = p_added,
        revision = revision + 1, updated_by = p_actor, updated_at = clock_timestamp()
    where shop_id = p_shop and accounting_day = p_day and revision = p_revision
    returning * into saved;
  end if;
  if not found then return jsonb_build_object('code', 'CASH_RESERVE_CHANGED'); end if;
  return jsonb_build_object('code', 'SAVED', 'cashFloat', saved.opening_cash,
    'cashAdded', saved.added_cash, 'revision', saved.revision);
end;
$$;

revoke all on function public.read_daily_cashier_reserve(text,date),
  public.save_daily_cashier_reserve(text,date,text,numeric,numeric,integer) from public, anon, authenticated;
grant execute on function public.read_daily_cashier_reserve(text,date),
  public.save_daily_cashier_reserve(text,date,text,numeric,numeric,integer) to service_role;

commit;
