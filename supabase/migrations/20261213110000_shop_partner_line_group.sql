alter table public.shops
  add column partner_group_id text check (partner_group_id ~ '^C[0-9a-fA-F]{32}$'),
  add column partner_group_name text;
