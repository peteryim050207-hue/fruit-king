-- ============================================================
-- 水果大王 · 第 15 轮增量（schema4.sql）
-- 好友在线/离线状态 + 个人主页隐身后，好友看到的在线状态变离线。
-- 用法：Supabase SQL Editor 粘贴运行（可重复执行）。
-- 新项目顺序：schema.sql → schema2.sql → schema3.sql → schema4.sql
-- ============================================================

alter table public.fk_profiles add column if not exists last_seen_ms bigint not null default 0;
alter table public.fk_profiles add column if not exists invisible   boolean not null default false;

-- 登录用户心跳：记录最后在线时间；隐身时仍记录心跳，但好友查询时按离线显示。
create or replace function public.fk_user_beat()
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  p uuid := auth.uid();
  now_ms bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  if p is null then raise exception '未登录'; end if;
  update public.fk_profiles set last_seen_ms = now_ms where uid = p;
  return jsonb_build_object('ok', true, 'last_seen_ms', now_ms);
end $$;

-- 个人主页隐身穿插开关。
create or replace function public.fk_set_invisible(p_invisible boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  p uuid := auth.uid();
  v boolean := coalesce(p_invisible, false);
  now_ms bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  if p is null then raise exception '未登录'; end if;
  update public.fk_profiles set invisible = v, last_seen_ms = now_ms where uid = p;
  if not found then raise exception '档案不存在'; end if;
  return jsonb_build_object('ok', true, 'invisible', v);
end $$;

-- 好友列表：与旧版相同的字段 + online（75 秒内有心跳且未隐身算在线）。
create or replace function public.fk_friends()
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid();
begin
  if p is null then raise exception '未登录'; end if;
  return (select coalesce(jsonb_agg(t order by t.best desc), '[]'::jsonb) from (
    select q.uid::text as uid,
           coalesce(nullif(q.nickname,''), split_part(q.email,'@',1), '果友') as name,
           q.avatar, q.slice_best as best, q.coins,
           (select count(*) from jsonb_object_keys(q.card_map) k) as cards,
           (not q.invisible and q.last_seen_ms >=
             (extract(epoch from clock_timestamp()) * 1000)::bigint - 75000) as online
    from fk_friends f join fk_profiles q on q.uid = f.peer
    where f.uid = p) t);
end $$;

-- 我的存档：新增 invisible（自己的隐身开关）与 last_seen_ms。
create or replace function public.fk_get_state()
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); r fk_profiles; nc int;
begin
  if p is null then raise exception '未登录'; end if;
  insert into fk_profiles (uid) values (p) on conflict (uid) do nothing;
  select * into r from fk_profiles where uid = p;
  select count(*) into nc from jsonb_object_keys(r.card_map);
  return jsonb_build_object(
    'coins', r.coins, 'cards_total', r.cards_total, 'scans', r.scans,
    'slice_best', r.slice_best, 'slice_earn', r.slice_earn, 'slice_sliced', r.slice_sliced,
    'pulls', r.pulls, 'card_map', r.card_map, 'upg', r.upg,
    'nickname', r.nickname, 'avatar', r.avatar, 'cards', nc,
    'ach', r.ach, 'code', coalesce(r.code,''), 'spent_n', r.spent_n,
    'invisible', r.invisible, 'last_seen_ms', r.last_seen_ms);
end $$;

revoke all on function public.fk_user_beat() from public, anon;
revoke all on function public.fk_set_invisible(boolean) from public, anon;
grant execute on function public.fk_user_beat() to authenticated;
grant execute on function public.fk_set_invisible(boolean) to authenticated;

-- 自检
select column_name, column_default
from information_schema.columns
where table_schema='public' and table_name='fk_profiles'
  and column_name in ('last_seen_ms','invisible')
order by column_name;
