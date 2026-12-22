begin;
create table public.shop_camera_settings (
  shop_id text primary key references public.shops(shop_id) on delete cascade,
  camera_name text not null check (char_length(btrim(camera_name)) between 1 and 80),
  channel_id text not null check (channel_id ~ '^UC[A-Za-z0-9_-]{22}$'),
  live_video_id text check (live_video_id ~ '^[A-Za-z0-9_-]{11}$')
);
alter table public.shop_camera_settings enable row level security;
revoke all on public.shop_camera_settings from public, anon, authenticated;
grant select, insert, update on public.shop_camera_settings to service_role;

insert into public.shop_camera_settings (shop_id, camera_name, channel_id)
select shop_id, 'กล้องบ่อกุ้ง', 'UCp6WdrgLGC4BY_GE90Z1Enw'
from public.shops where shop_id = 'SHOP_005'
on conflict (shop_id) do nothing;
commit;
