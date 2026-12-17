-- ============================================================
-- 水果大王 · 云版第 8/9 轮增量（schema2.sql）v3
-- 用法：Supabase 控制台 → SQL Editor → New query → 粘贴本文件 → Run
-- 可重复执行。新增：好友、排行榜、识别记录、成就（服务端判定+领10000币）、
-- 变幻卡解锁（收集并消耗该大类 **每一种** 白色卡各 10 张，原子扣除）、
-- 新普通卡入池、卡池总数 253。成就共 28 项（落在 20-30 项区间）。
-- 重复执行本文件可把旧版 20 张累计规则升级为「每种各 10 张」。
-- 第 11 轮：新账号 / 重置后的初始水果币 = 0（coins 列默认值改为 0）。
-- ============================================================

-- ---------- 1. 档案补字段 ----------
alter table public.fk_profiles add column if not exists code     text unique;
alter table public.fk_profiles add column if not exists ach      jsonb not null default '{}'::jsonb;
alter table public.fk_profiles add column if not exists spent_n  int   not null default 0;
-- 初始水果币：0。已有账号的余额不会因重跑本文件而改动。
alter table public.fk_profiles alter column coins set default 0;
-- 新建账号的默认卡池总数也必须是 253（否则新账号首帧显示 211）。
alter table public.fk_profiles alter column cards_total set default 253;
update public.fk_profiles set cards_total = 253 where cards_total <> 253;

-- ---------- 2. 好友 / 识别记录表 ----------
create table if not exists public.fk_friends (
  uid        uuid not null references auth.users (id) on delete cascade,
  peer       uuid not null references auth.users (id) on delete cascade,
  created_ms bigint not null default (extract(epoch from now()) * 1000)::bigint,
  primary key (uid, peer),
  check (uid <> peer)
);
create table if not exists public.fk_sightings (
  id         bigserial primary key,
  uid        uuid not null references auth.users (id) on delete cascade,
  fruit      text not null,
  variety    text not null default '',
  ripe       text not null default '',
  created_ms bigint not null default (extract(epoch from now()) * 1000)::bigint
);
create index if not exists fk_sight_idx on public.fk_sightings (uid, created_ms desc);

alter table public.fk_friends   enable row level security;
alter table public.fk_sightings enable row level security;
drop policy if exists fk_fr_self on public.fk_friends;
create policy fk_fr_self on public.fk_friends for select using (auth.uid() = uid);
drop policy if exists fk_si_self on public.fk_sightings;
create policy fk_si_self on public.fk_sightings for select using (auth.uid() = uid);

-- ---------- 3. 邀请码（惰性生成，无需回填） ----------
create or replace function public.fk_my_code()
returns text language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); c text; i int; alpha text;
begin
  if p is null then raise exception '未登录'; end if;
  select code into c from fk_profiles where uid = p;
  if c is not null and c <> '' then return c; end if;
  for i in 1..20 loop
    alpha := upper(translate(md5(random()::text || clock_timestamp()::text),
      'abdefgijlmnoqrstuvwz', 'ABEGHJKLMNPQRSTUVWXYZ23456789'));
    c := substr(alpha, 1, 6);
    begin
      update fk_profiles set code = c where uid = p and (code is null or code = '');
      select code into c from fk_profiles where uid = p;
      return c;
    exception when unique_violation then null;
    end;
  end loop;
  raise exception '邀请码生成失败，请重试';
end $$;

-- ---------- 4. 好友增删查 ----------
create or replace function public.fk_add_friend(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); other uuid; v_code text;
begin
  if p is null then raise exception '未登录'; end if;
  v_code := upper(trim(coalesce(p_code, '')));
  if char_length(v_code) <> 6 then raise exception '邀请码应为 6 位'; end if;
  -- 变量名不能和列名相同，否则 PL/pgSQL 会报 column reference "code" is ambiguous。
  select uid into other from fk_profiles where fk_profiles.code = v_code limit 1;
  if other is null then raise exception '找不到这个邀请码'; end if;
  if other = p then raise exception '这是你自己的邀请码'; end if;
  if (select count(*) from fk_friends where uid = p) >= 200 then raise exception '好友数量已达上限 200'; end if;
  insert into fk_friends(uid, peer) values (p, other) on conflict do nothing;
  insert into fk_friends(uid, peer) values (other, p) on conflict do nothing;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.fk_friends()
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid();
begin
  if p is null then raise exception '未登录'; end if;
  return (select coalesce(jsonb_agg(t order by t.best desc), '[]'::jsonb) from (
    select q.uid::text as uid,
           coalesce(nullif(q.nickname,''), split_part(q.email,'@',1), '果友') as name,
           q.avatar, q.slice_best as best, q.coins,
           (select count(*) from jsonb_object_keys(q.card_map) k) as cards
    from fk_friends f join fk_profiles q on q.uid = f.peer
    where f.uid = p) t);
end $$;

create or replace function public.fk_remove_friend(p_uid text)
returns void language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); o uuid;
begin
  if p is null then raise exception '未登录'; end if;
  begin o := p_uid::uuid; exception when others then raise exception '参数不合法'; end;
  -- 好友关系是互关：任意一方解除，两个方向都移除（与前端“双方排行榜都会移除”的文案一致）。
  delete from fk_friends where (uid = p and peer = o) or (uid = o and peer = p);
end $$;

-- ---------- 5. 排行榜（我 + 好友，按切水果最高分；并列按累计切开） ----------
create or replace function public.fk_leaderboard()
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid();
begin
  if p is null then raise exception '未登录'; end if;
  return (select coalesce(jsonb_agg(t order by t.rk), '[]'::jsonb) from (
    select row_number() over (order by q.slice_best desc, q.slice_sliced desc) as rk,
           q.uid::text as uid,
           coalesce(nullif(q.nickname,''), split_part(q.email,'@',1), '果友') as name,
           q.avatar, q.slice_best as best, q.slice_sliced as sliced,
           (q.uid = p) as me
    from fk_profiles q
    where q.uid = p
       or q.uid in (select peer from fk_friends where uid = p)) t);
end $$;

-- ---------- 6. 识别记录（一次调用同时：记录 + 计数） ----------
create or replace function public.fk_add_sighting(p_fruit text, p_variety text, p_ripe text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); f text;
begin
  if p is null then raise exception '未登录'; end if;
  f := left(trim(coalesce(p_fruit, '')), 40);
  if f = '' then raise exception '识别结果为空，未记录'; end if;
  insert into fk_sightings(uid, fruit, variety, ripe)
    values (p, f, left(coalesce(p_variety,''), 40), left(coalesce(p_ripe,''), 20));
  update fk_profiles set scans = scans + 1 where uid = p;
  delete from fk_sightings where uid = p and id not in
    (select id from fk_sightings where uid = p order by created_ms desc limit 2000);
  return jsonb_build_object('count', (select count(*) from fk_sightings where uid = p));
end $$;

create or replace function public.fk_sightings(p_limit int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); lim int;
begin
  if p is null then raise exception '未登录'; end if;
  lim := greatest(1, least(coalesce(p_limit, 200), 500));
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'fruit', s.fruit, 'variety', s.variety, 'ripe', s.ripe, 'ms', s.created_ms)
      order by s.created_ms desc), '[]'::jsonb)
    from (select * from fk_sightings where uid = p order by created_ms desc limit lim) s);
end $$;

-- ---------- 7. 成就定义（28 个，全部可由档案字段/表统计判定） ----------
create table if not exists public.fk_ach (
  key text primary key, name text not null, descr text not null, icon text not null,
  metric text not null, goal bigint not null check (goal > 0));
insert into public.fk_ach (key, name, descr, icon, metric, goal) values
  ('a01','初次见面','完成第一次水果识别','🔍','scans',1),
  ('a02','火眼金睛','累计识别 10 次水果','👁️','scans',10),
  ('a04','图鉴新手','收集 10 张不同卡牌','🎴','cards',10),
  ('a05','图鉴达人','收集 50 张不同卡牌','📚','cards',50),
  ('a06','图鉴大师','收集 120 张不同卡牌','🏛️','cards',120),
  ('a07','全家福','集齐全部 253 张卡牌','🌈','cards',253),
  ('a08','初尝金卡','获得第一张金卡闪卡','🥇','golds',1),
  ('a09','金光闪闪','集齐 20 张不同金卡','✨','golds',20),
  ('a10','炼金术士','集齐全部 60 张金卡','💎','golds',60),
  ('a11','初试刀锋','累计切开 100 颗水果','🔪','sliced_total',100),
  ('a12','百果斩','累计切开 1000 颗水果','⚔️','sliced_total',1000),
  ('a14','一刀超人','单局得分突破 2000','🗡️','slice_best',2000),
  ('a15','小有积蓄','切水果累计获得 10 万币','🪙','slice_earn',100000),
  ('a16','百万富翁','切水果累计获得 100 万币','💰','slice_earn',1000000),
  ('a17','富可敌国','切水果累计获得 1000 万币','🏦','slice_earn',10000000),
  ('a18','试手气','完成第一次抽卡','🎁','pulls',1),
  ('a20','豪掷千金','累计抽卡 200 次','🎰','pulls',200),
  ('a21','育苗','解锁升级树第 1 项','🌱','upg',1),
  ('a23','独木成林','解锁全部 41 项升级','🌳','upg',41),
  ('a24','果实累累','解锁第一张变幻卡','🔮','huans',1),
  ('a25','变幻莫测','解锁 10 张变幻卡','🌠','huans',10),
  ('a26','万象更新','集齐 29 张变幻卡','🪄','huans',29),
  ('a27','尝遍百果','识别记录出现 30 种不同水果','🧺','sight_fruit',30),
  ('a28','社交达人','添加 1 位好友','🤝','friends',1),
  ('a29','果友圈','添加 5 位好友','🫂','friends',5),
  ('a30','榜上有名','进入好友榜前三','🏅','rank',3),
  ('a31','登顶','位列好友榜第一','👑','rank',1),
  ('a32','变幻工坊','累计消耗 200 张白色卡','🏭','spent',200)
on conflict (key) do update
  set name = excluded.name, descr = excluded.descr, icon = excluded.icon,
      metric = excluded.metric, goal = excluded.goal;
-- 旧版曾定义过 32 项，重复执行时清掉已经移除的 4 项，确保页面只显示 28 项。
delete from public.fk_ach where key not in
  ('a01','a02','a04','a05','a06','a07','a08','a09','a10','a11','a12','a14',
   'a15','a16','a17','a18','a20','a21','a23','a24','a25','a26','a27','a28',
   'a29','a30','a31','a32');

-- 指标取值（rank 语义为"当前名次"，越小越好）
create or replace function public.fk_metric(m text, r fk_profiles, p uuid)
returns bigint language plpgsql security definer set search_path = public as $$
declare v bigint := 0;
begin
  if m = 'scans'         then v := r.scans;
  elsif m = 'slice_earn' then v := r.slice_earn;
  elsif m = 'slice_best' then v := r.slice_best;
  elsif m = 'sliced_total' then v := r.slice_sliced;
  elsif m = 'pulls'      then v := r.pulls;
  elsif m = 'spent'      then v := r.spent_n;
  elsif m = 'cards'      then v := (select count(*) from jsonb_object_keys(r.card_map) k);
  elsif m = 'golds'      then v := (select count(*) from jsonb_object_keys(r.card_map) k where left(k,1) = 'g');
  elsif m = 'huans'      then v := (select count(*) from jsonb_object_keys(r.card_map) k where left(k,1) = 'h');
  elsif m = 'upg'        then v := (select count(*) from jsonb_array_elements_text(r.upg) x);
  elsif m = 'sight_fruit' then v := (select count(distinct s.fruit) from fk_sightings s where s.uid = p);
  elsif m = 'friends'    then v := (select count(*) from fk_friends f where f.uid = p);
  elsif m = 'rank' then
    -- 没有好友时不参与排名：否则 0 好友的新号会因为“自己排第 1”而直接完成“登顶”。
    if not exists (select 1 from fk_friends f where f.uid = p) then
      v := 2147483647;   -- 前端把该哨兵值显示为「添加好友后开始排名」
    else
      v := 1 + (select count(*) from fk_profiles q
                 join fk_friends f on f.peer = q.uid and f.uid = p
                where q.slice_best > r.slice_best
                   or (q.slice_best = r.slice_best and q.slice_sliced > r.slice_sliced));
    end if;
  else v := 0; end if;
  return v;
end $$;

create or replace function public.fk_achievements()
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); r fk_profiles; out jsonb := '[]'::jsonb; a fk_ach; cur bigint; done boolean;
begin
  if p is null then raise exception '未登录'; end if;
  select * into r from fk_profiles where uid = p;
  if not found then raise exception '档案不存在'; end if;
  for a in select * from fk_ach order by key loop
    cur := public.fk_metric(a.metric, r, p);
    if a.metric = 'rank' then done := (cur <= a.goal); else done := (cur >= a.goal); end if;
    out := out || jsonb_build_object('key', a.key, 'name', a.name, 'descr', a.descr,
      'icon', a.icon, 'goal', a.goal,
      'cur', (case when a.metric = 'rank' then cur else least(cur, a.goal) end),
      'raw', cur, 'done', done, 'claimed', jsonb_exists(r.ach, a.key));
  end loop;
  return jsonb_build_object('list', out,
    'claimed', (select count(*) from jsonb_array_elements(out) e where (e->>'claimed')::boolean),
    'ready',   (select count(*) from jsonb_array_elements(out) e where (e->>'done')::boolean and not (e->>'claimed')::boolean));
end $$;

create or replace function public.fk_claim(p_key text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); r fk_profiles; a fk_ach; cur bigint; reward bigint := 10000;
begin
  if p is null then raise exception '未登录'; end if;
  select * into a from fk_ach where key = p_key;
  if not found then raise exception '成就不存在'; end if;
  select * into r from fk_profiles where uid = p for update;
  if not found then raise exception '档案不存在'; end if;
  if jsonb_exists(r.ach, p_key) then raise exception '该成就奖励已领取'; end if;
  cur := public.fk_metric(a.metric, r, p);
  if a.metric = 'rank' then
    if cur > a.goal then raise exception '尚未达成条件'; end if;
  elsif cur < a.goal then raise exception '尚未达成条件'; end if;
  update fk_profiles
     set coins = coins + reward,
         ach = r.ach || jsonb_build_object(p_key, (extract(epoch from now()) * 1000)::bigint)
   where uid = p;
  insert into fk_ledger(uid, kind, delta, coins_after, detail)
    values (p, 'achieve', reward, r.coins + reward, jsonb_build_object('key', p_key));
  return jsonb_build_object('coins', r.coins + reward, 'key', p_key, 'reward', reward);
end $$;

-- ---------- 8. 新普通卡入抽卡池（变幻卡不入池） ----------
insert into public.fk_card_pool (series, id, weight)
  select 'n', generate_series(152, 164), 1 on conflict do nothing;

-- ---------- 9. 变幻卡与大类成员 ----------
-- need = 每一种同类白卡的份数。解锁时必须对大类中的每一种白卡都凑满 need 张。
create table if not exists public.fk_huan (
  hid int primary key, cat text not null, need int not null default 10 check (need > 0), name text not null);
insert into public.fk_huan (hid, cat, need, name) values
  (1,'热带水果',10,'热带水果·变幻'),(2,'柑橘类',10,'柑橘类·变幻'),
  (3,'热带小众果',10,'热带小众果·变幻'),(4,'葡萄',10,'葡萄·变幻'),
  (5,'蕉类',10,'蕉类·变幻'),(6,'仁果类',10,'仁果类·变幻'),
  (7,'枣',10,'枣·变幻'),(8,'浆果类',10,'浆果类·变幻'),
  (9,'功能性浆果',10,'功能性浆果·变幻'),(10,'瓜类',10,'瓜类·变幻'),
  (11,'核果类',10,'核果类·变幻'),(12,'猕猴桃',10,'猕猴桃·变幻'),
  (13,'莓类',10,'莓类·变幻'),(14,'番荔枝',10,'番荔枝·变幻'),
  (15,'越橘',10,'越橘·变幻'),(16,'超级浆果',10,'超级浆果·变幻'),
  (17,'功能性小果',10,'功能性小果·变幻'),(18,'醋栗',10,'醋栗·变幻'),
  (19,'柿',10,'柿·变幻'),(20,'树莓',10,'树莓·变幻'),
  (21,'桃',10,'桃·变幻'),(22,'茄科果',10,'茄科果·变幻'),
  (23,'山林野果',10,'山林野果·变幻'),(24,'李',10,'李·变幻'),
  (25,'枣椰类',10,'枣椰类·变幻'),(26,'梅',10,'梅·变幻'),
  (27,'热带野果',10,'热带野果·变幻'),(28,'草莓',10,'草莓·变幻'),
  (29,'青果类',10,'青果类·变幻')
on conflict (hid) do update set cat = excluded.cat, need = excluded.need, name = excluded.name;

create table if not exists public.fk_cat_members (
  cat text not null, card_id int not null, primary key (cat, card_id));

insert into public.fk_cat_members (cat, card_id) values
  ('热带水果', 95),
  ('热带水果', 96),
  ('热带水果', 97),
  ('热带水果', 98),
  ('热带水果', 99),
  ('热带水果', 100),
  ('热带水果', 121),
  ('热带水果', 122),
  ('热带水果', 123),
  ('热带水果', 126),
  ('热带水果', 127),
  ('热带水果', 128),
  ('热带水果', 159),
  ('柑橘类', 28),
  ('柑橘类', 29),
  ('柑橘类', 30),
  ('柑橘类', 31),
  ('柑橘类', 32),
  ('柑橘类', 33),
  ('柑橘类', 34),
  ('柑橘类', 35),
  ('柑橘类', 36),
  ('柑橘类', 37),
  ('柑橘类', 38),
  ('柑橘类', 39),
  ('柑橘类', 40),
  ('柑橘类', 41),
  ('柑橘类', 42),
  ('柑橘类', 43),
  ('柑橘类', 44),
  ('热带小众果', 102),
  ('热带小众果', 103),
  ('热带小众果', 104),
  ('热带小众果', 105),
  ('热带小众果', 106),
  ('热带小众果', 108),
  ('热带小众果', 109),
  ('热带小众果', 110),
  ('热带小众果', 111),
  ('热带小众果', 112),
  ('热带小众果', 113),
  ('热带小众果', 115),
  ('热带小众果', 119),
  ('热带小众果', 133),
  ('热带小众果', 136),
  ('热带小众果', 137),
  ('热带小众果', 151),
  ('热带小众果', 160),
  ('葡萄', 80),
  ('葡萄', 81),
  ('葡萄', 82),
  ('葡萄', 83),
  ('葡萄', 84),
  ('葡萄', 85),
  ('葡萄', 86),
  ('葡萄', 87),
  ('葡萄', 88),
  ('葡萄', 89),
  ('葡萄', 90),
  ('蕉类', 120),
  ('蕉类', 138),
  ('蕉类', 139),
  ('蕉类', 140),
  ('蕉类', 141),
  ('蕉类', 142),
  ('蕉类', 143),
  ('蕉类', 144),
  ('蕉类', 156),
  ('仁果类', 1),
  ('仁果类', 2),
  ('仁果类', 3),
  ('仁果类', 4),
  ('仁果类', 5),
  ('仁果类', 6),
  ('仁果类', 25),
  ('仁果类', 114),
  ('仁果类', 132),
  ('仁果类', 153),
  ('枣', 15),
  ('枣', 16),
  ('枣', 17),
  ('枣', 18),
  ('枣', 19),
  ('枣', 20),
  ('枣', 21),
  ('浆果类', 47),
  ('浆果类', 62),
  ('浆果类', 68),
  ('浆果类', 148),
  ('浆果类', 149),
  ('浆果类', 150),
  ('功能性浆果', 63),
  ('功能性浆果', 65),
  ('功能性浆果', 66),
  ('功能性浆果', 67),
  ('功能性浆果', 78),
  ('瓜类', 131),
  ('瓜类', 146),
  ('瓜类', 147),
  ('瓜类', 154),
  ('瓜类', 161),
  ('核果类', 13),
  ('核果类', 14),
  ('核果类', 124),
  ('核果类', 125),
  ('核果类', 158),
  ('猕猴桃', 91),
  ('猕猴桃', 92),
  ('猕猴桃', 93),
  ('猕猴桃', 94),
  ('莓类', 51),
  ('莓类', 52),
  ('莓类', 53),
  ('莓类', 74),
  ('莓类', 75),
  ('番荔枝', 101),
  ('番荔枝', 107),
  ('番荔枝', 134),
  ('番荔枝', 135),
  ('越橘', 58),
  ('越橘', 59),
  ('越橘', 60),
  ('越橘', 61),
  ('越橘', 76),
  ('超级浆果', 71),
  ('超级浆果', 72),
  ('超级浆果', 73),
  ('功能性小果', 69),
  ('功能性小果', 70),
  ('功能性小果', 77),
  ('功能性小果', 157),
  ('醋栗', 54),
  ('醋栗', 55),
  ('醋栗', 56),
  ('醋栗', 57),
  ('柿', 22),
  ('柿', 23),
  ('柿', 24),
  ('树莓', 48),
  ('树莓', 49),
  ('树莓', 50),
  ('桃', 7),
  ('桃', 8),
  ('桃', 9),
  ('桃', 152),
  ('茄科果', 129),
  ('茄科果', 130),
  ('茄科果', 155),
  ('山林野果', 64),
  ('山林野果', 79),
  ('山林野果', 117),
  ('山林野果', 162),
  ('李', 10),
  ('李', 11),
  ('李', 12),
  ('枣椰类', 145),
  ('枣椰类', 164),
  ('梅', 27),
  ('热带野果', 116),
  ('热带野果', 163),
  ('草莓', 45),
  ('草莓', 46),
  ('青果类', 26),
  ('青果类', 118)
on conflict (cat, card_id) do nothing;

-- 解锁进度（供前端展示）。
-- 规则（用户原话）：搜集并消耗此大类的白色卡牌，每种各十张。
-- 例：仁果类有 10 种白卡，则需要每种都达到 10 张（共 100 张）才能解锁「仁果类·变幻」。
-- 返回：need=每种所需张数；kinds=大类白卡种数；ready_kinds=已凑满 need 的种数；
--       have=当前持有总数；need_total=kinds*need；items=每一种白卡的当前持有数。
create or replace function public.fk_huan_progress()
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); r fk_profiles;
begin
  if p is null then raise exception '未登录'; end if;
  select * into r from fk_profiles where uid = p;
  if not found then raise exception '档案不存在'; end if;
  return (select coalesce(jsonb_agg(x.j order by x.hid), '[]'::jsonb) from (
    select h.hid, jsonb_build_object(
      'hid', h.hid, 'cat', h.cat, 'name', h.name, 'need', h.need,
      'kinds', (select count(*) from fk_cat_members cm where cm.cat = h.cat),
      'ready_kinds', (select count(*) from fk_cat_members cm
                        where cm.cat = h.cat
                          and coalesce((r.card_map ->> ('n' || cm.card_id))::int, 0) >= h.need),
      'have', (select coalesce(sum(coalesce((r.card_map ->> ('n' || cm.card_id))::int, 0)), 0)
                 from fk_cat_members cm where cm.cat = h.cat),
      'need_total', (select count(*) * h.need from fk_cat_members cm where cm.cat = h.cat),
      'owned', jsonb_exists(r.card_map, 'h' || h.hid),
      'items', (select coalesce(jsonb_agg(jsonb_build_object(
                    'id', cm.card_id,
                    'have', coalesce((r.card_map ->> ('n' || cm.card_id))::int, 0)
                  ) order by cm.card_id), '[]'::jsonb)
                  from fk_cat_members cm where cm.cat = h.cat)
    ) as j
    from fk_huan h
  ) x);
end $$;

-- 解锁变幻卡：必须对该大类的 **每一种** 白色卡各持有 need 张，然后每一种各扣 need 张。
-- 任意一种不足即整单失败，不扣任何卡（先完整校验，再修改 m）。
create or replace function public.fk_unlock_huan(p_hid int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  p uuid := auth.uid(); h fk_huan; r fk_profiles;
  kinds int; ready int; spent int := 0; m jsonb; rec record; k text; c int;
begin
  if p is null then raise exception '未登录'; end if;
  select * into h from fk_huan where hid = p_hid;
  if not found then raise exception '变幻卡不存在'; end if;
  select * into r from fk_profiles where uid = p for update;
  if not found then raise exception '档案不存在'; end if;
  if jsonb_exists(r.card_map, 'h' || p_hid) then raise exception '已拥有该变幻卡'; end if;

  select count(*) into kinds from fk_cat_members cm where cm.cat = h.cat;
  if kinds = 0 then raise exception '该大类没有白色卡，无法解锁'; end if;
  select count(*) into ready from fk_cat_members cm
    where cm.cat = h.cat
      and coalesce((r.card_map ->> ('n' || cm.card_id))::int, 0) >= h.need;
  if ready < kinds then
    raise exception '白色卡不足：「%」大类共 % 种白卡，其中 % 种已凑满每种 % 张，还差 % 种未凑齐',
      h.cat, kinds, ready, h.need, (kinds - ready);
  end if;

  m := r.card_map;
  for rec in
    select cm.card_id from fk_cat_members cm
     where cm.cat = h.cat order by cm.card_id
  loop
    k := 'n' || rec.card_id;
    c := coalesce((m ->> k)::int, 0);
    if c < h.need then raise exception '白色卡扣除校验失败，已取消'; end if;
    if c - h.need <= 0 then
      m := m - k;
    else
      m := jsonb_set(m, array[k], to_jsonb(c - h.need), true);
    end if;
    spent := spent + h.need;
  end loop;

  if spent <> kinds * h.need then raise exception '扣除校验失败，已取消'; end if;
  m := jsonb_set(m, array['h' || p_hid], to_jsonb(1), true);

  update fk_profiles
     set card_map = m, spent_n = spent_n + spent, cards_total = 253
   where uid = p;
  insert into fk_ledger(uid, kind, delta, coins_after, detail)
    values (p, 'huan', 0, r.coins,
      jsonb_build_object('hid', p_hid, 'cat', h.cat, 'consumed', spent, 'kinds', kinds, 'per_kind', h.need));
  return jsonb_build_object('card_map', m, 'hid', p_hid, 'consumed', spent,
    'kinds', kinds, 'per_kind', h.need, 'spent_n', r.spent_n + spent);
end $$;

-- ---------- 10. 存档读取扩展（含成就/邀请码/消耗数） ----------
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
    'ach', r.ach, 'code', coalesce(r.code,''), 'spent_n', r.spent_n);
end $$;

-- ---------- 10b. 重置存档（覆盖旧版：卡池总数 253，并一并清掉成就/消耗/识别记录） ----------
create or replace function public.fk_reset_self()
returns jsonb language plpgsql security definer set search_path = public as $$
declare p uuid := auth.uid(); before_coins bigint;
begin
  if p is null then raise exception '未登录'; end if;
  select coins into before_coins from fk_profiles where uid = p for update;
  if not found then raise exception '档案不存在'; end if;
  update fk_profiles
     set coins = 0, cards_total = 253, scans = 0,
         slice_best = 0, slice_earn = 0, slice_sliced = 0,
         pulls = 0, card_map = '{}'::jsonb, upg = '[]'::jsonb,
         ach = '{}'::jsonb, spent_n = 0
   where uid = p;
  delete from fk_sightings where uid = p;
  insert into fk_ledger(uid, kind, delta, coins_after, detail)
    values (p, 'reset', 0 - coalesce(before_coins, 0), 0, '{}'::jsonb);
  return public.fk_get_state();
end $$;

-- ---------- 11. 授权 ----------
grant usage on schema public to anon, authenticated;
grant select on public.fk_ach, public.fk_huan, public.fk_cat_members to authenticated;
revoke insert, update, delete on public.fk_profiles, public.fk_ledger,
  public.fk_friends, public.fk_sightings from anon, authenticated;
grant execute on all functions in schema public to authenticated;
alter default privileges in schema public grant execute on functions to authenticated;

-- ---------- 12. 自检 ----------
select (select count(*) from fk_ach)          as 成就数,
       (select count(*) from fk_huan)         as 变幻卡数,
       (select count(*) from fk_cat_members)  as 大类成员数,
       (select count(*) from fk_card_pool)    as 抽卡池数,
       (select cards_total from fk_profiles limit 1) as 卡池总数;
