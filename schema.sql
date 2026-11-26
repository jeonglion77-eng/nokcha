
-- =========================================
-- 녹촤 데이터베이스 전체 설정
-- Supabase SQL Editor에서 한 번 실행하세요.
-- =========================================

create extension if not exists pgcrypto;

-- 1. 회원 프로필
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  nickname text not null default '독자',
  role text not null default 'member' check (role in ('admin','member')),
  cookies integer not null default 10 check (cookies >= 0),
  created_at timestamptz not null default now()
);

-- 2. 작품
create table if not exists public.works (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  synopsis text not null default '',
  cover_url text,
  genre text,
  status text not null default 'ongoing'
    check (status in ('ongoing','hiatus','completed')),
  featured boolean not null default false,
  created_at timestamptz not null default now()
);

-- 3. 회차
create table if not exists public.episodes (
  id uuid primary key default gen_random_uuid(),
  work_id uuid not null references public.works(id) on delete cascade,
  episode_no integer not null check (episode_no > 0),
  title text not null,
  body text not null,
  cookie_price integer not null default 0 check (cookie_price >= 0),
  publish_at timestamptz not null default now(),
  early_access boolean not null default true,
  created_at timestamptz not null default now(),
  unique(work_id, episode_no)
);

-- 4. 즐겨찾기
create table if not exists public.favorites (
  user_id uuid not null references auth.users(id) on delete cascade,
  work_id uuid not null references public.works(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key(user_id, work_id)
);

-- 5. 유료 회차 소장 내역
create table if not exists public.unlocks (
  user_id uuid not null references auth.users(id) on delete cascade,
  episode_id uuid not null references public.episodes(id) on delete cascade,
  unlocked_at timestamptz not null default now(),
  primary key(user_id, episode_id)
);

-- 6. 룰렛 참여 기록
create table if not exists public.roulette_logs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  played_on date not null default (timezone('utc',now()))::date,
  prize integer not null,
  created_at timestamptz not null default now(),
  unique(user_id, played_on)
);

-- =========================================
-- 첫 번째 가입자는 관리자, 이후 가입자는 일반 회원
-- =========================================

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  assigned_role text;
begin
  perform pg_advisory_xact_lock(731902);

  if not exists (select 1 from public.profiles) then
    assigned_role := 'admin';
  else
    assigned_role := 'member';
  end if;

  insert into public.profiles(id, nickname, role, cookies)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'nickname', '독자'),
    assigned_role,
    10
  );

  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;

create trigger on_auth_user_created
after insert on auth.users
for each row execute procedure public.handle_new_user();

-- =========================================
-- 관리자 확인 함수
-- =========================================

create or replace function public.is_admin()
returns boolean
language sql
security definer
stable
set search_path = public
as $$
  select exists (
    select 1
    from public.profiles
    where id = auth.uid()
      and role = 'admin'
  );
$$;

-- =========================================
-- RLS 보안 설정
-- =========================================

alter table public.profiles enable row level security;
alter table public.works enable row level security;
alter table public.episodes enable row level security;
alter table public.favorites enable row level security;
alter table public.unlocks enable row level security;
alter table public.roulette_logs enable row level security;

-- 기존 정책 제거
drop policy if exists "profile read own" on public.profiles;
drop policy if exists "works public read" on public.works;
drop policy if exists "admin manages works" on public.works;
drop policy if exists "admin manages episodes" on public.episodes;
drop policy if exists "favorites read own" on public.favorites;
drop policy if exists "favorites insert own" on public.favorites;
drop policy if exists "favorites delete own" on public.favorites;
drop policy if exists "unlocks read own" on public.unlocks;
drop policy if exists "roulette read own" on public.roulette_logs;

-- 프로필은 본인만 조회 가능
create policy "profile read own"
on public.profiles for select
to authenticated
using (id = auth.uid() or public.is_admin());

-- 작품 정보는 누구나 읽을 수 있음
create policy "works public read"
on public.works for select
to anon, authenticated
using (true);

-- 작품 등록/수정/삭제는 관리자만 가능
create policy "admin manages works"
on public.works for all
to authenticated
using (public.is_admin())
with check (public.is_admin());

-- 회차 본문은 직접 조회할 수 없고 관리자만 관리 가능
create policy "admin manages episodes"
on public.episodes for all
to authenticated
using (public.is_admin())
with check (public.is_admin());

-- 즐겨찾기
create policy "favorites read own"
on public.favorites for select
to authenticated
using (user_id = auth.uid());

create policy "favorites insert own"
on public.favorites for insert
to authenticated
with check (user_id = auth.uid());

create policy "favorites delete own"
on public.favorites for delete
to authenticated
using (user_id = auth.uid());

-- 소장 내역은 본인만 확인
create policy "unlocks read own"
on public.unlocks for select
to authenticated
using (user_id = auth.uid());

-- 룰렛 기록은 본인만 확인
create policy "roulette read own"
on public.roulette_logs for select
to authenticated
using (user_id = auth.uid());

-- =========================================
-- 회차 목록 조회
-- 본문(body)은 절대 반환하지 않습니다.
-- =========================================

create or replace function public.list_episode_metadata()
returns table (
  id uuid,
  work_id uuid,
  episode_no integer,
  title text,
  cookie_price integer,
  publish_at timestamptz,
  is_public boolean,
  is_upcoming boolean,
  can_early_unlock boolean,
  is_unlocked boolean
)
language sql
security definer
stable
set search_path = public
as $$
  select
    e.id,
    e.work_id,
    e.episode_no,
    e.title,
    e.cookie_price,
    e.publish_at,

    (
      w.status <> 'hiatus'
      and e.publish_at <= now()
    ) as is_public,

    (e.publish_at > now()) as is_upcoming,

    (
      w.status <> 'hiatus'
      and e.publish_at > now()
      and e.cookie_price > 0
      and e.early_access = true
    ) as can_early_unlock,

    exists (
      select 1
      from public.unlocks u
      where u.episode_id = e.id
        and u.user_id = auth.uid()
    ) as is_unlocked

  from public.episodes e
  join public.works w on w.id = e.work_id
  order by e.work_id, e.episode_no;
$$;

-- =========================================
-- 회차 열람 및 쿠키 차감
-- =========================================

create or replace function public.unlock_episode(p_episode_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid;
  v_episode public.episodes%rowtype;
  v_status text;
  v_already_unlocked boolean;
  v_balance integer;
begin
  v_user := auth.uid();

  if v_user is null then
    return jsonb_build_object('error','로그인이 필요합니다.');
  end if;

  select e.*
  into v_episode
  from public.episodes e
  where e.id = p_episode_id;

  if not found then
    return jsonb_build_object('error','회차를 찾을 수 없습니다.');
  end if;

  select w.status
  into v_status
  from public.works w
  where w.id = v_episode.work_id;

  select exists (
    select 1
    from public.unlocks
    where user_id = v_user
      and episode_id = p_episode_id
  ) into v_already_unlocked;

  -- 이미 소장한 회차는 언제든 열람 가능
  if v_already_unlocked then
    return jsonb_build_object('body',v_episode.body,'already_unlocked',true);
  end if;

  -- 휴재 중에는 새로운 회차 열람 및 선공개 차단
  if v_status = 'hiatus' then
    return jsonb_build_object('error','현재 휴재 중인 작품입니다.');
  end if;

  -- 무료 회차는 공개 시간이 지나야 열람 가능
  if v_episode.cookie_price = 0 then
    if v_episode.publish_at > now() then
      return jsonb_build_object('error','아직 공개되지 않은 회차입니다.');
    end if;

    return jsonb_build_object('body',v_episode.body,'already_unlocked',false);
  end if;

  -- 유료 회차: 정식 공개 전에는 선공개 허용 회차만 구매 가능
  if v_episode.publish_at > now() and not v_episode.early_access then
    return jsonb_build_object('error','아직 선공개가 허용되지 않은 회차입니다.');
  end if;

  -- 쿠키 차감은 원자적으로 처리
  update public.profiles
  set cookies = cookies - v_episode.cookie_price
  where id = v_user
    and cookies >= v_episode.cookie_price;

  if not found then
    return jsonb_build_object('error','쿠키가 부족합니다.');
  end if;

  insert into public.unlocks(user_id, episode_id)
  values (v_user, p_episode_id)
  on conflict do nothing;

  select cookies into v_balance
  from public.profiles
  where id = v_user;

  return jsonb_build_object(
    'body',v_episode.body,
    'already_unlocked',false,
    'remaining_cookies',v_balance
  );
end;
$$;

-- =========================================
-- 쿠키 룰렛: 하루 한 번
-- =========================================

create or replace function public.spin_cookie_roulette()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid;
  v_today date;
  v_prize integer;
  v_balance integer;
begin
  v_user := auth.uid();
  v_today := (timezone('utc',now()))::date;

  if v_user is null then
    return jsonb_build_object('error','로그인이 필요합니다.');
  end if;

  -- 중복 참여 방지
  if exists (
    select 1
    from public.roulette_logs
    where user_id = v_user
      and played_on = v_today
  ) then
    return jsonb_build_object('error','오늘은 이미 룰렛에 참여했어요.');
  end if;

  -- 당첨 쿠키: 1, 2, 3, 5, 10개
  v_prize := (
    array[1,2,3,5,10]
  )[floor(random()*5)::integer+1];

  insert into public.roulette_logs(user_id, played_on, prize)
  values (v_user, v_today, v_prize);

  update public.profiles
  set cookies = cookies + v_prize
  where id = v_user;

  select cookies into v_balance
  from public.profiles
  where id = v_user;

  return jsonb_build_object(
    'prize',v_prize,
    'balance',v_balance
  );
end;
$$;

-- =========================================
-- 함수 실행 권한
-- =========================================

grant execute on function public.is_admin() to authenticated;
grant execute on function public.list_episode_metadata() to anon, authenticated;
grant execute on function public.unlock_episode(uuid) to authenticated;
grant execute on function public.spin_cookie_roulette() to authenticated;

-- 테이블 권한
grant select on public.works to anon, authenticated;
grant select, insert, update, delete on public.works to authenticated;
grant select, insert, update, delete on public.episodes to authenticated;
grant select on public.profiles to authenticated;
grant select, insert, delete on public.favorites to authenticated;
grant select on public.unlocks to authenticated;
grant select on public.roulette_logs to authenticated;
