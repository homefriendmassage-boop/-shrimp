begin;

-- Preserve the installed correction routine and its locks, accounting and audit logic.
do $$
declare
  definition text;
  previous_guard constant text := 'if coalesce(actor_role,'''') not in (''Cashier'',''Admin'',''Superadmin'') then return ''ADMIN_REQUIRED''; end if;';
  broader_guard constant text := replace(previous_guard, '''Superadmin''', '''Superadmin'',''MC''');
  mc_guard constant text := 'if coalesce(actor_role,'''') not in (''Cashier'',''Admin'',''Superadmin'') and not (coalesce(actor_role,'''') = ''MC'' and p_operation in (''move'',''remove'')) then return ''ADMIN_REQUIRED''; end if;';
begin
  definition := pg_get_functiondef('public.correct_cash_table_bet(text,text,text,text,uuid,uuid,text,text,text,numeric,text,numeric)'::regprocedure);
  if strpos(definition, mc_guard) > 0 or strpos(definition, broader_guard) > 0 then return; end if;
  if strpos(definition, previous_guard) = 0
    or strpos(definition, 'item.settlement_weight is not null') = 0
    or strpos(definition, 'for update') = 0
  then
    raise exception 'Unexpected cash correction routine. Verify the installed definition before enabling MC corrections.';
  end if;
  execute replace(definition, previous_guard, mc_guard);
end;
$$;

commit;
