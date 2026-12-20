begin;

-- The report runs as the API caller. It only needs the posting and allocation fields.
grant select (shop_id, id, method, allocations, status, reviewed_at)
  on shop_finance_private.table_payment_entries to service_role;

commit;
