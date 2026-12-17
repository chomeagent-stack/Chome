-- CHOMEDICINE portal — 🌱 씨앗(Seed) 문장 DB + 관리자 RPC (2026-12-17)
-- Applied with the Supabase management API `database/query` endpoint against project
-- pvybkncphhikodngyaxw. Re-runnable: every object is `if not exists`s / `create or replace`.
--
-- What this adds on top of mushim/supabase/seeds.sql (the per-account one-sentence record,
-- which this file does not touch):
--   public.mushim_seed_quotes        앱의 `한 문장 골라보기` 가 읽는 **문장 사전** (150문장)
--   mushim_admin_seed_quotes()       관리자 목록(검색·필터·분포 요약)
--   mushim_admin_seed_quote_save()   새 문장 / 고치기 (한 문장·80자 검사를 서버에서도)
--   mushim_admin_seed_quote_delete() 문장 지우기
--   mushim_admin_seed_quote_flag()   추천(is_recommended) / 활성(is_active) 한 번에 바꾸기
--
-- Security
--   RLS 켜짐.
--     · select — `anon`·`authenticated` 는 **is_active = true** 인 문장만 읽습니다(앱이 직접 읽는 곳).
--       팀 계정(`is_chomedicine_team()`)은 비활성 문장까지 읽습니다(관리 화면).
--     · insert / update / delete — `authenticated` 중 팀 계정만.
--   관리자 함수는 전부 SECURITY DEFINER 이고 시작에서 `is_chomedicine_team()` 을 검사합니다
--   (다른 mushim_admin_*() 와 같은 방식). `anon` 에는 실행 권한을 주지 않습니다.
--
-- 문장 규칙 (앱 `src/engine/seed.ts` `validateSeed` 와 같은 선)
--   · char_length(btrim(...)) between 1 and 80 — 국문·영문 모두
--   · 한 문장 — 끝 문장 부호 하나를 떼고 남은 본문에 문장 부호가 있으면 거절(`multi`)

create extension if not exists pgcrypto;

-- ------------------------------------------------------------- table ------
create table if not exists public.mushim_seed_quotes (
  id             uuid primary key default gen_random_uuid(),
  -- 집중·고요·활력·실행·환희·수면
  goal           text not null check (goal in ('focus', 'calm', 'energy', 'action', 'bliss', 'sleep')),
  -- 고전·철학 / 마음챙김·호흡 / 뇌과학·심리 / 현대·문학 / 자기암시
  category       text not null default '자기암시',
  text_ko        text not null check (char_length(btrim(text_ko)) between 1 and 80),
  text_en        text not null check (char_length(btrim(text_en)) between 1 and 80),
  author_ko      text,
  author_en      text,
  source_note    text,
  -- 앱 `오늘의 추천` 에 먼저 나오는 문장
  is_recommended boolean not null default false,
  -- 끄면 앱에서 보이지 않습니다(지우지 않고 숨기기).
  is_active      boolean not null default true,
  sort_order     integer not null default 0,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  constraint mushim_seed_quotes_ko_key unique (text_ko)
);

comment on table public.mushim_seed_quotes is
  'MUSHIM 씨앗(Seed): 앱의 `한 문장 골라보기` 가 읽는 문장 사전. 앱은 is_active = true 인 행만 읽습니다.';
comment on column public.mushim_seed_quotes.goal is
  '집중(focus)·고요(calm)·활력(energy)·실행(action)·환희(bliss)·수면(sleep) — 앱의 여섯 결.';
comment on column public.mushim_seed_quotes.category is
  '고전·철학 / 마음챙김·호흡 / 뇌과학·심리 / 현대·문학 / 자기암시.';
comment on column public.mushim_seed_quotes.author_ko is
  '없거나 MUSHIM 오리지널이면 앱이 저자 줄을 그리지 않거나 `MUSHIM 오리지널` 로 보여 줍니다.';

create index if not exists mushim_seed_quotes_browse_idx
  on public.mushim_seed_quotes (is_active, goal, sort_order);
create index if not exists mushim_seed_quotes_recommended_idx
  on public.mushim_seed_quotes (goal, sort_order) where is_recommended and is_active;

-- updated_at 자동 갱신
create or replace function public.mushim_seed_quotes_touch()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists mushim_seed_quotes_touch on public.mushim_seed_quotes;
create trigger mushim_seed_quotes_touch
  before update on public.mushim_seed_quotes
  for each row execute function public.mushim_seed_quotes_touch();

-- --------------------------------------------------------------- RLS ------
alter table public.mushim_seed_quotes enable row level security;

revoke all on table public.mushim_seed_quotes from anon, authenticated;
grant select on table public.mushim_seed_quotes to anon, authenticated;
grant insert, update, delete on table public.mushim_seed_quotes to authenticated;

-- 앱(비로그인 포함)은 살아 있는 문장만 읽습니다.
drop policy if exists mushim_seed_quotes_read_public on public.mushim_seed_quotes;
create policy mushim_seed_quotes_read_public on public.mushim_seed_quotes
  for select to anon, authenticated
  using (is_active = true);

-- 팀 계정은 비활성 문장까지 읽습니다(관리 화면).
drop policy if exists mushim_seed_quotes_read_team on public.mushim_seed_quotes;
create policy mushim_seed_quotes_read_team on public.mushim_seed_quotes
  for select to authenticated
  using (public.is_chomedicine_team());

-- 쓰기는 팀 계정만.
drop policy if exists mushim_seed_quotes_write_team on public.mushim_seed_quotes;
create policy mushim_seed_quotes_write_team on public.mushim_seed_quotes
  for all to authenticated
  using (public.is_chomedicine_team())
  with check (public.is_chomedicine_team());

-- ------------------------------------------------------- 문장 규칙 helper ------
-- 한 문장 판정 — 앱과 같은 선(끝 부호 하나를 떼고 남은 본문에 부호가 없어야 함).
create or replace function public.mushim_seed_quote_problem(p_text text)
returns text
language plpgsql
immutable
set search_path = public, pg_temp
as $$
declare
  v text := btrim(regexp_replace(coalesce(p_text, ''), '\s+', ' ', 'g'));
  v_body text;
begin
  if v = '' then
    return 'empty';
  end if;
  if char_length(v) > 80 then
    return 'long';
  end if;
  v_body := regexp_replace(v, '[.!?…。！？]+$', '');
  if v_body ~ '[.!?…。！？]' then
    return 'multi';
  end if;
  return null;
end;
$$;

comment on function public.mushim_seed_quote_problem(text) is
  'MUSHIM 씨앗 문장 검사 — empty / long(80자 초과) / multi(두 문장 이상) / null(통과).';

-- ------------------------------------------------------------- admin ------
create or replace function public.mushim_admin_seed_quotes(
  p_query       text default null,
  p_goal        text default null,
  p_category    text default null,
  p_recommended boolean default null,
  p_active      text default null      -- 'all' | 'active' | 'inactive'
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_q     text := nullif(btrim(coalesce(p_query, '')), '');
  v_goal  text := lower(nullif(btrim(coalesce(p_goal, '')), ''));
  v_cat   text := nullif(btrim(coalesce(p_category, '')), '');
  v_act   text := lower(coalesce(nullif(btrim(coalesce(p_active, '')), ''), 'all'));
  v_row   record;
  v_list  jsonb := '[]'::jsonb;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  for v_row in
    select q.*
      from public.mushim_seed_quotes q
     where (v_goal is null or v_goal = 'all' or q.goal = v_goal)
       and (v_cat is null or q.category = v_cat)
       and (p_recommended is null or q.is_recommended = p_recommended)
       and (v_act = 'all'
            or (v_act = 'active' and q.is_active)
            or (v_act = 'inactive' and not q.is_active))
       and (v_q is null
            or q.text_ko ilike '%' || v_q || '%'
            or q.text_en ilike '%' || v_q || '%'
            or q.author_ko ilike '%' || v_q || '%'
            or q.author_en ilike '%' || v_q || '%'
            or q.source_note ilike '%' || v_q || '%')
     order by q.goal, q.sort_order, q.created_at
     limit 400
  loop
    v_list := v_list || jsonb_build_object(
      'id',            v_row.id,
      'goal',          v_row.goal,
      'category',      v_row.category,
      'textKo',        v_row.text_ko,
      'textEn',        v_row.text_en,
      'authorKo',      v_row.author_ko,
      'authorEn',      v_row.author_en,
      'sourceNote',    v_row.source_note,
      'isRecommended', v_row.is_recommended,
      'isActive',      v_row.is_active,
      'sortOrder',     v_row.sort_order,
      'updatedAt',     v_row.updated_at
    );
  end loop;

  return jsonb_build_object(
    'counts', jsonb_build_object(
      'total',       (select count(*) from public.mushim_seed_quotes),
      'active',      (select count(*) from public.mushim_seed_quotes where is_active),
      'recommended', (select count(*) from public.mushim_seed_quotes where is_recommended and is_active),
      'shown',       jsonb_array_length(v_list),
      'byGoal',      (select coalesce(jsonb_object_agg(g.goal, g.n), '{}'::jsonb)
                        from (select goal, count(*) as n
                                from public.mushim_seed_quotes
                               where is_active
                               group by goal) g),
      'byCategory',  (select coalesce(jsonb_object_agg(c.category, c.n), '{}'::jsonb)
                        from (select category, count(*) as n
                                from public.mushim_seed_quotes
                               where is_active
                               group by category) c)
    ),
    'quotes', v_list
  );
end;
$$;

-- 새 문장(p_id 가 null) 또는 고치기. 값이 null 이면 기존 값을 그대로 둡니다.
create or replace function public.mushim_admin_seed_quote_save(
  p_id             uuid    default null,
  p_goal           text    default null,
  p_category       text    default null,
  p_text_ko        text    default null,
  p_text_en        text    default null,
  p_author_ko      text    default null,
  p_author_en      text    default null,
  p_source_note    text    default null,
  p_is_recommended boolean default null,
  p_is_active      boolean default null,
  p_sort_order     integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_goal  text := lower(nullif(btrim(coalesce(p_goal, '')), ''));
  v_cat   text := nullif(btrim(coalesce(p_category, '')), '');
  v_ko    text := btrim(regexp_replace(coalesce(p_text_ko, ''), '\s+', ' ', 'g'));
  v_en    text := btrim(regexp_replace(coalesce(p_text_en, ''), '\s+', ' ', 'g'));
  v_ak    text := nullif(btrim(coalesce(p_author_ko, '')), '');
  v_ae    text := nullif(btrim(coalesce(p_author_en, '')), '');
  v_src   text := nullif(btrim(coalesce(p_source_note, '')), '');
  v_row   public.mushim_seed_quotes;
  v_bad   text;
  v_sort  integer;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  if p_id is null then
    -- 새 문장
    if v_goal is null or v_goal not in ('focus', 'calm', 'energy', 'action', 'bliss', 'sleep') then
      return jsonb_build_object('ok', false, 'reason', 'goal');
    end if;
    v_bad := public.mushim_seed_quote_problem(v_ko);
    if v_bad is not null then
      return jsonb_build_object('ok', false, 'reason', 'ko-' || v_bad);
    end if;
    v_bad := public.mushim_seed_quote_problem(v_en);
    if v_bad is not null then
      return jsonb_build_object('ok', false, 'reason', 'en-' || v_bad);
    end if;
    if exists (select 1 from public.mushim_seed_quotes where text_ko = v_ko) then
      return jsonb_build_object('ok', false, 'reason', 'duplicate');
    end if;

    v_sort := coalesce(p_sort_order,
                       (select coalesce(max(sort_order), 0) + 10 from public.mushim_seed_quotes where goal = v_goal));

    insert into public.mushim_seed_quotes
      (goal, category, text_ko, text_en, author_ko, author_en, source_note,
       is_recommended, is_active, sort_order)
    values
      (v_goal, coalesce(v_cat, '자기암시'), v_ko, v_en, v_ak, v_ae, v_src,
       coalesce(p_is_recommended, false), coalesce(p_is_active, true), v_sort)
    returning * into v_row;

    return jsonb_build_object('ok', true, 'created', true, 'id', v_row.id, 'sortOrder', v_row.sort_order);
  end if;

  -- 고치기 — 넘기지 않은 값은 그대로
  select * into v_row from public.mushim_seed_quotes where id = p_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not-found');
  end if;

  if v_ko <> '' then
    v_bad := public.mushim_seed_quote_problem(v_ko);
    if v_bad is not null then
      return jsonb_build_object('ok', false, 'reason', 'ko-' || v_bad);
    end if;
  end if;
  if v_en <> '' then
    v_bad := public.mushim_seed_quote_problem(v_en);
    if v_bad is not null then
      return jsonb_build_object('ok', false, 'reason', 'en-' || v_bad);
    end if;
  end if;
  if v_ko <> '' and v_ko <> v_row.text_ko
     and exists (select 1 from public.mushim_seed_quotes where text_ko = v_ko and id <> p_id) then
    return jsonb_build_object('ok', false, 'reason', 'duplicate');
  end if;
  if v_goal is not null and v_goal not in ('focus', 'calm', 'energy', 'action', 'bliss', 'sleep') then
    return jsonb_build_object('ok', false, 'reason', 'goal');
  end if;

  update public.mushim_seed_quotes
     set goal           = coalesce(v_goal, goal),
         category       = coalesce(v_cat, category),
         text_ko        = coalesce(nullif(v_ko, ''), text_ko),
         text_en        = coalesce(nullif(v_en, ''), text_en),
         author_ko      = coalesce(v_ak, author_ko),
         author_en      = coalesce(v_ae, author_en),
         source_note    = coalesce(v_src, source_note),
         is_recommended = coalesce(p_is_recommended, is_recommended),
         is_active      = coalesce(p_is_active, is_active),
         sort_order     = coalesce(p_sort_order, sort_order)
   where id = p_id
   returning * into v_row;

  return jsonb_build_object('ok', true, 'created', false, 'id', v_row.id);
end;
$$;

create or replace function public.mushim_admin_seed_quote_flag(
  p_id             uuid,
  p_is_recommended boolean default null,
  p_is_active      boolean default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.mushim_seed_quotes;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  update public.mushim_seed_quotes
     set is_recommended = coalesce(p_is_recommended, is_recommended),
         is_active      = coalesce(p_is_active, is_active)
   where id = p_id
   returning * into v_row;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not-found');
  end if;

  return jsonb_build_object('ok', true, 'id', v_row.id,
                            'isRecommended', v_row.is_recommended, 'isActive', v_row.is_active);
end;
$$;

create or replace function public.mushim_admin_seed_quote_delete(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;
  delete from public.mushim_seed_quotes where id = p_id;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not-found');
  end if;
  return jsonb_build_object('ok', true, 'deleted', true);
end;
$$;

-- ------------------------------------------------------------- grants ------
do $$
declare
  v_fn text;
begin
  for v_fn in
    select p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')'
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('mushim_admin_seed_quotes', 'mushim_admin_seed_quote_save',
                         'mushim_admin_seed_quote_flag', 'mushim_admin_seed_quote_delete')
  loop
    execute format('revoke all on function public.%s from public, anon', v_fn);
    execute format('grant execute on function public.%s to authenticated', v_fn);
  end loop;
end $$;

-- anon 은 표를 직접 읽기만 합니다(read policy 가 is_active 로 자릅니다).
revoke execute on function public.mushim_seed_quote_problem(text) from public;
grant execute on function public.mushim_seed_quote_problem(text) to anon, authenticated;
