-- ============================================================
-- 水果大王 · 第 12 轮增量（schema3.sql）
-- 在线人数：匿名访客也可上报心跳；75 秒内有心跳算在线，每 20 秒刷新。
-- 用法：Supabase SQL Editor 粘贴运行（可重复执行）。新项目：schema.sql → schema2.sql → schema3.sql
-- ============================================================

create table if not exists public.fk_online (
  cid          text primary key,
  last_seen_ms bigint not null
);
create index if not exists fk_online_seen_idx on public.fk_online (last_seen_ms desc);
alter table public.fk_online enable row level security;
revoke all on public.fk_online from anon, authenticated;

create or replace function public.fk_online_beat(p_cid text)
returns integer
language plpgsql security definer set search_path = public as $$
declare
  v text;
  now_ms bigint;
  n integer;
begin
  v := left(btrim(coalesce(p_cid, '')), 64);
  if char_length(v) < 8 then
    raise exception 'invalid client id';
  end if;
  now_ms := (extract(epoch from clock_timestamp()) * 1000)::bigint;
  insert into fk_online(cid, last_seen_ms) values (v, now_ms)
    on conflict (cid) do update set last_seen_ms = excluded.last_seen_ms;
  -- 清理 1 天前的僵尸记录
  delete from fk_online where last_seen_ms < now_ms - 86400000;
  select count(*) into n from fk_online where last_seen_ms >= now_ms - 75000;
  return n;
end $$;

grant execute on function public.fk_online_beat(text) to anon, authenticated;

-- 自检
select count(*) as 在线人数表行数 from public.fk_online;
