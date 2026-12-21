-- CHOMEDICINE portal — MUSHIM admin tab (2026-12-16)
-- Applied with the Supabase management API `database/query` endpoint against project
-- pvybkncphhikodngyaxw. Re-runnable: every object is `if not exists` / `create or replace`.
--
-- What this adds on top of mushim/supabase/forest.sql + invite_codes.sql (neither of
-- which is touched by the app's own RPCs):
--   mushim_forest_reports.status / reviewed_at / reviewed_by   신고 처리 상태 (open|resolved|dismissed)
--   mushim_bans                                                서비스 이용 정지 명단
--   mushim_banned_guard()  + triggers                          정지된 계정의 숲 참여·숨점 적립을 서버에서 막음
--   mushim_admin_*()      13 functions                         관리자 탭이 부르는 RPC (전부 is_chomedicine_team() 검사)
--   mushim_admin_accounts()                                     👥 Accounts 탭 — auth.users 전 계정 목록(숲 참여 여부·숨점·최근 로그인)
--
-- Security: every admin function is SECURITY DEFINER and starts with
--   if not public.is_chomedicine_team() then raise exception ... errcode 42501
-- so a signed-in app user (or an anonymous auth session) gets an error, not rows.
-- `anon` and `authenticated` have no direct table access (RLS on, no policies, grants revoked).

create extension if not exists pgcrypto;

-- ------------------------------------------------------------ reports ------
alter table public.mushim_forest_reports
  add column if not exists status text not null default 'open'
    check (status in ('open', 'resolved', 'dismissed')),
  add column if not exists reviewed_at timestamptz,
  add column if not exists reviewed_by text;

comment on column public.mushim_forest_reports.status is
  'MUSHIM admin: open = 아직 보지 않음, resolved = 조치함, dismissed = 신고 기각.';

create index if not exists mushim_forest_reports_status_idx
  on public.mushim_forest_reports (status, created_at desc);

-- --------------------------------------------------------------- bans ------
create table if not exists public.mushim_bans (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  reason     text,
  banned_by  text,
  banned_at  timestamptz not null default now()
);

comment on table public.mushim_bans is
  'MUSHIM admin: 정지된 계정. 트리거가 숲 참여·숨점 적립·신고·차단 쓰기를 서버에서 거부합니다.';

alter table public.mushim_bans enable row level security;
revoke all on table public.mushim_bans from anon, authenticated;

-- A banned account cannot add a forest membership, a breath-point row, a report or a block.
create or replace function public.mushim_banned_guard()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user uuid;
begin
  v_user := coalesce(
    (to_jsonb(new) ->> 'user_id')::uuid,
    (to_jsonb(new) ->> 'reporter_id')::uuid
  );
  if v_user is not null and exists (select 1 from public.mushim_bans b where b.user_id = v_user) then
    raise exception 'mushim: this account is restricted' using errcode = '42501';
  end if;
  return new;
end;
$$;

drop trigger if exists mushim_forest_members_banned on public.mushim_forest_members;
create trigger mushim_forest_members_banned
  before insert on public.mushim_forest_members
  for each row execute function public.mushim_banned_guard();

drop trigger if exists mushim_breath_points_banned on public.mushim_breath_points;
create trigger mushim_breath_points_banned
  before insert on public.mushim_breath_points
  for each row execute function public.mushim_banned_guard();

drop trigger if exists mushim_forest_reports_banned on public.mushim_forest_reports;
create trigger mushim_forest_reports_banned
  before insert on public.mushim_forest_reports
  for each row execute function public.mushim_banned_guard();

drop trigger if exists mushim_forest_blocks_banned on public.mushim_forest_blocks;
create trigger mushim_forest_blocks_banned
  before insert on public.mushim_forest_blocks
  for each row execute function public.mushim_banned_guard();

-- ------------------------------------------------------------ metrics ------
create or replace function public.mushim_admin_metrics()
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_users    integer;
  v_accounts integer;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  select count(*) into v_users from (
    select user_id from public.mushim_breath_points
    union
    select user_id from public.mushim_forest_members
  ) u;

  select count(*) into v_accounts from auth.users;

  return jsonb_build_object(
    'users',        v_users,
    'accounts',     v_accounts,
    'devices',      (select count(distinct device_id) from public.mushim_invite_redemptions),
    'forests',      (select count(*) from public.mushim_forests),
    'forestsActive',(select count(*) from public.mushim_forests where active),
    'members',      (select count(*) from public.mushim_forest_members),
    'sessions',     (select count(*) from public.mushim_breath_points),
    'points',       (select coalesce(sum(points), 0) from public.mushim_breath_points),
    'sessionsToday',(select count(*) from public.mushim_breath_points where day = current_date),
    'pointsToday',  (select coalesce(sum(points), 0) from public.mushim_breath_points where day = current_date),
    'reportsTotal', (select count(*) from public.mushim_forest_reports),
    'reportsOpen',  (select count(*) from public.mushim_forest_reports where status = 'open'),
    'blocks',       (select count(*) from public.mushim_forest_blocks),
    'bans',         (select count(*) from public.mushim_bans),
    'codes',        (select count(*) from public.mushim_invite_codes),
    'codesActive',  (select count(*) from public.mushim_invite_codes where active)
  );
end;
$$;

-- ------------------------------------------------------ friend forests ------
create or replace function public.mushim_admin_forests(
  p_query          text default null,
  p_include_closed boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_q text := nullif(btrim(coalesce(p_query, '')), '');
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  return jsonb_build_object(
    'forests', coalesce((
      select jsonb_agg(entry order by created_at desc)
        from (
          select f.created_at,
                 jsonb_build_object(
                   'id',         f.id,
                   'code',       f.code,
                   'name',       f.name,
                   'active',     f.active,
                   'ownerId',    f.owner_id,
                   'createdAt',  f.created_at,
                   'memberCount', (select count(*) from public.mushim_forest_members m where m.forest_id = f.id),
                   'totalPoints', (select coalesce(sum(bp.points), 0)
                                     from public.mushim_breath_points bp
                                    where bp.user_id in (select m.user_id from public.mushim_forest_members m
                                                          where m.forest_id = f.id)),
                   'members',    coalesce((
                     select jsonb_agg(jsonb_build_object(
                              'userId',   m.user_id,
                              'name',     m.name,
                              'email',    u.email,
                              'points',   (select coalesce(sum(bp.points), 0)
                                             from public.mushim_breath_points bp where bp.user_id = m.user_id),
                              'joinedAt', m.joined_at,
                              'banned',   exists (select 1 from public.mushim_bans b where b.user_id = m.user_id)
                            ) order by m.joined_at asc)
                       from public.mushim_forest_members m
                       left join auth.users u on u.id = m.user_id
                      where m.forest_id = f.id), '[]'::jsonb)
                 ) as entry
            from public.mushim_forests f
           where (p_include_closed or f.active)
             and (v_q is null
                  or f.name ilike '%' || v_q || '%'
                  or f.code ilike '%' || v_q || '%')
           order by f.created_at desc
           limit 300
        ) s
    ), '[]'::jsonb)
  );
end;
$$;

-- ------------------------------------------------------------- reports ------
create or replace function public.mushim_admin_reports(
  p_status text default 'open',
  p_limit  integer default 100
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_status text := lower(btrim(coalesce(p_status, 'open')));
  v_limit  integer := greatest(1, least(500, coalesce(p_limit, 100)));
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;
  if v_status not in ('all', 'open', 'resolved', 'dismissed') then
    v_status := 'open';
  end if;

  return jsonb_build_object(
    'counts', jsonb_build_object(
      'open',      (select count(*) from public.mushim_forest_reports where status = 'open'),
      'resolved',  (select count(*) from public.mushim_forest_reports where status = 'resolved'),
      'dismissed', (select count(*) from public.mushim_forest_reports where status = 'dismissed'),
      'total',     (select count(*) from public.mushim_forest_reports)
    ),
    'reports', coalesce((
      with picked as (
        select r.*, f.name as forest_name, f.code as forest_code,
               ru.email as reporter_email, pu.email as reported_email,
               rm.name as reporter_name, pm.name as reported_name
          from public.mushim_forest_reports r
          left join public.mushim_forests f        on f.id = r.forest_id
          left join auth.users ru                  on ru.id = r.reporter_id
          left join auth.users pu                  on pu.id = r.reported_id
          left join public.mushim_forest_members rm on rm.forest_id = r.forest_id and rm.user_id = r.reporter_id
          left join public.mushim_forest_members pm on pm.forest_id = r.forest_id and pm.user_id = r.reported_id
         where v_status = 'all' or r.status = v_status
         order by r.created_at desc
         limit v_limit
      )
      select jsonb_agg(jsonb_build_object(
               'id',            p.id,
               'reason',        p.reason,
               'status',        p.status,
               'createdAt',     p.created_at,
               'reviewedAt',    p.reviewed_at,
               'forestId',      p.forest_id,
               'forestName',    p.forest_name,
               'forestCode',    p.forest_code,
               'reporterId',    p.reporter_id,
               'reporterEmail', p.reporter_email,
               'reporterName',  p.reporter_name,
               'reportedId',    p.reported_id,
               'reportedEmail', p.reported_email,
               'reportedName',  p.reported_name,
               'reportedBanned', exists (select 1 from public.mushim_bans b where b.user_id = p.reported_id)
             ) order by p.created_at desc)
        from picked p
    ), '[]'::jsonb)
  );
end;
$$;

create or replace function public.mushim_admin_set_report_status(
  p_id     bigint,
  p_status text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_status text := lower(btrim(coalesce(p_status, '')));
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;
  if v_status not in ('open', 'resolved', 'dismissed') then
    return jsonb_build_object('ok', false, 'reason', 'status');
  end if;

  update public.mushim_forest_reports
     set status      = v_status,
         reviewed_at = case when v_status = 'open' then null else now() end,
         reviewed_by = case when v_status = 'open' then null else coalesce(auth.jwt() ->> 'email', 'team') end
   where id = p_id;

  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not-found');
  end if;
  return jsonb_build_object('ok', true, 'status', v_status);
end;
$$;

-- ------------------------------------------------- forests / members -------
-- 멤버 한 명을 내보냅니다. 숲에 아무도 남지 않으면 숲도 함께 닫습니다(빈 숲이 코드를 잡고 있지 않게).
create or replace function public.mushim_admin_remove_member(
  p_forest uuid,
  p_user   uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_left integer;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  delete from public.mushim_forest_members where forest_id = p_forest and user_id = p_user;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not-member');
  end if;

  select count(*) into v_left from public.mushim_forest_members where forest_id = p_forest;
  if v_left = 0 then
    update public.mushim_forests set active = false, owner_id = null where id = p_forest;
    return jsonb_build_object('ok', true, 'removed', true, 'forestClosed', true);
  end if;

  update public.mushim_forests
     set owner_id = (select user_id from public.mushim_forest_members
                      where forest_id = p_forest order by joined_at asc limit 1)
   where id = p_forest and owner_id = p_user;

  return jsonb_build_object('ok', true, 'removed', true, 'forestClosed', false, 'membersLeft', v_left);
end;
$$;

-- 숲을 닫습니다(멤버는 모두 나오고, 숲 행은 active = false 로 남겨 신고 기록을 지키지 않습니다).
create or replace function public.mushim_admin_close_forest(p_forest uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_members integer;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  if not exists (select 1 from public.mushim_forests where id = p_forest) then
    return jsonb_build_object('ok', false, 'reason', 'not-found');
  end if;

  select count(*) into v_members from public.mushim_forest_members where forest_id = p_forest;
  delete from public.mushim_forest_members where forest_id = p_forest;
  update public.mushim_forests set active = false, owner_id = null where id = p_forest;

  return jsonb_build_object('ok', true, 'membersReleased', v_members);
end;
$$;

create or replace function public.mushim_admin_set_forest_active(
  p_forest uuid,
  p_active boolean
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;
  update public.mushim_forests set active = coalesce(p_active, true) where id = p_forest;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not-found');
  end if;
  return jsonb_build_object('ok', true, 'active', coalesce(p_active, true));
end;
$$;

-- ------------------------------------------------------------ ban / ---- ----
create or replace function public.mushim_admin_ban_user(
  p_user   uuid,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_forest uuid;
  v_left   integer;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;
  if p_user is null then
    return jsonb_build_object('ok', false, 'reason', 'no-user');
  end if;
  if not exists (select 1 from auth.users where id = p_user) then
    return jsonb_build_object('ok', false, 'reason', 'no-user');
  end if;
  -- 관리자 계정은 정지 대상이 아닙니다(자신을 잠그는 사고를 막습니다).
  if exists (
    select 1 from auth.users u
     where u.id = p_user
       and lower(coalesce(u.email, '')) = any (array['nprc26@gmail.com', 'info@chomedicine.com',
                                                    'chomeagent@gmail.com', 'chomedicine@gmail.com'])
  ) then
    return jsonb_build_object('ok', false, 'reason', 'team');
  end if;

  insert into public.mushim_bans (user_id, reason, banned_by)
  values (p_user, left(nullif(btrim(coalesce(p_reason, '')), ''), 200), coalesce(auth.jwt() ->> 'email', 'team'))
  on conflict (user_id) do update
    set reason    = excluded.reason,
        banned_by = excluded.banned_by,
        banned_at = now();

  -- 정지와 동시에 숲에서 내보냅니다.
  select forest_id into v_forest from public.mushim_forest_members where user_id = p_user;
  if v_forest is not null then
    delete from public.mushim_forest_members where user_id = p_user;
    select count(*) into v_left from public.mushim_forest_members where forest_id = v_forest;
    if v_left = 0 then
      update public.mushim_forests set active = false, owner_id = null where id = v_forest;
    end if;
  end if;

  -- 그 사람이 받은 미처리 신고도 함께 정리 표시합니다.
  update public.mushim_forest_reports
     set status = 'resolved',
         reviewed_at = now(),
         reviewed_by = coalesce(auth.jwt() ->> 'email', 'team')
   where reported_id = p_user and status = 'open';

  return jsonb_build_object('ok', true, 'banned', true, 'leftForest', v_forest is not null);
end;
$$;

create or replace function public.mushim_admin_unban_user(p_user uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;
  delete from public.mushim_bans where user_id = p_user;
  return jsonb_build_object('ok', true, 'banned', false);
end;
$$;

-- -------------------------------------------------------- invite codes -----
create or replace function public.mushim_admin_codes()
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  return jsonb_build_object(
    'codes', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id',        c.id,
               'code',      c.code,
               'label',     c.label,
               'maxUses',   c.max_uses,
               'usedCount', c.used_count,
               'active',    c.active,
               'expiresAt', c.expires_at,
               'createdAt', c.created_at,
               'devices',   (select count(*) from public.mushim_invite_redemptions r where r.code_id = c.id),
               'lastSeen',  (select max(r.last_seen_at) from public.mushim_invite_redemptions r where r.code_id = c.id)
             ) order by c.created_at desc, c.code asc)
        from public.mushim_invite_codes c
    ), '[]'::jsonb)
  );
end;
$$;

create or replace function public.mushim_admin_create_code(
  p_label        text default null,
  p_max_uses     integer default 1,
  p_expires_days integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_code   text;
  v_try    integer := 0;
  v_uses   integer := greatest(1, least(100000, coalesce(p_max_uses, 1)));
  v_exp    timestamptz := case when coalesce(p_expires_days, 0) > 0
                               then now() + make_interval(days => least(3650, p_expires_days))
                               else null end;
  v_id     uuid;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  loop
    v_try := v_try + 1;
    v_code := 'MUSHIM-'
      || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
      || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
      || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
      || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
      || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
      || substr(v_alphabet, 1 + floor(random() * 32)::int, 1);
    exit when not exists (select 1 from public.mushim_invite_codes where upper(btrim(code)) = v_code);
    if v_try >= 12 then
      return jsonb_build_object('ok', false, 'reason', 'code');
    end if;
  end loop;

  insert into public.mushim_invite_codes (code, label, max_uses, expires_at)
  values (v_code, left(nullif(btrim(coalesce(p_label, '')), ''), 80), v_uses, v_exp)
  returning id into v_id;

  return jsonb_build_object('ok', true, 'id', v_id, 'code', v_code, 'maxUses', v_uses, 'expiresAt', v_exp);
end;
$$;

create or replace function public.mushim_admin_set_code_active(
  p_id     uuid,
  p_active boolean
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;
  update public.mushim_invite_codes set active = coalesce(p_active, true) where id = p_id;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not-found');
  end if;
  return jsonb_build_object('ok', true, 'active', coalesce(p_active, true));
end;
$$;

-- 관리자 UI의 새 코드 폼: 코드를 직접 넣거나(비우면 자동 생성) 같은 코드가 이미 있으면
-- 사용 한도만 새 값으로 올립니다(라벨·만료는 비어 있을 때만 채우고, active/used_count는 건드리지 않음).
create or replace function public.mushim_admin_upsert_code(
  p_code       text default null,
  p_label      text default null,
  p_max_uses   integer default 1,
  p_active     boolean default null,
  p_expires_at timestamptz default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_code   text := upper(btrim(coalesce(p_code, '')));
  v_try    integer := 0;
  v_uses   integer := greatest(1, least(100000, coalesce(p_max_uses, 1)));
  v_label  text := left(nullif(btrim(coalesce(p_label, '')), ''), 80);
  v_row    public.mushim_invite_codes;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  if v_code = '' then
    loop
      v_try := v_try + 1;
      v_code := 'MUSHIM-'
        || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
        || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
        || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
        || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
        || substr(v_alphabet, 1 + floor(random() * 32)::int, 1)
        || substr(v_alphabet, 1 + floor(random() * 32)::int, 1);
      exit when not exists (select 1 from public.mushim_invite_codes where upper(btrim(code)) = v_code);
      if v_try >= 12 then
        return jsonb_build_object('ok', false, 'reason', 'code');
      end if;
    end loop;
  elsif length(v_code) < 3 or length(v_code) > 64 or v_code !~ '^[A-Z0-9][A-Z0-9_-]*$' then
    return jsonb_build_object('ok', false, 'reason', 'code-format');
  end if;

  select * into v_row
    from public.mushim_invite_codes
   where upper(btrim(code)) = v_code
   for update;

  if found then
    update public.mushim_invite_codes
       set label      = coalesce(v_label, label),
           max_uses   = v_uses,
           active     = coalesce(p_active, active),
           expires_at = coalesce(p_expires_at, expires_at)
     where id = v_row.id
     returning * into v_row;
    return jsonb_build_object('ok', true, 'created', false, 'id', v_row.id, 'code', v_row.code,
                              'label', v_row.label, 'maxUses', v_row.max_uses, 'usedCount', v_row.used_count,
                              'active', v_row.active, 'expiresAt', v_row.expires_at);
  end if;

  insert into public.mushim_invite_codes (code, label, max_uses, active, expires_at)
  values (v_code, v_label, v_uses, coalesce(p_active, true), p_expires_at)
  returning * into v_row;

  return jsonb_build_object('ok', true, 'created', true, 'id', v_row.id, 'code', v_row.code,
                            'label', v_row.label, 'maxUses', v_row.max_uses, 'usedCount', v_row.used_count,
                            'active', v_row.active, 'expiresAt', v_row.expires_at);
end;
$$;

-- 기존 코드 조정: max_uses 직접 지정(p_max_uses) 또는 더하기(p_add_uses), active, label(''=지우기),
-- 만료일(p_expires_at / p_clear_expires). 넘기지 않은(NULL) 값은 그대로 둡니다.
create or replace function public.mushim_admin_update_code(
  p_id            uuid,
  p_max_uses      integer default null,
  p_add_uses      integer default null,
  p_active        boolean default null,
  p_label         text default null,
  p_expires_at    timestamptz default null,
  p_clear_expires boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row   public.mushim_invite_codes;
  v_max   integer;
  v_label text;
  v_exp   timestamptz;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;

  select * into v_row from public.mushim_invite_codes where id = p_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not-found');
  end if;

  v_max := v_row.max_uses;
  if p_add_uses is not null then
    v_max := v_max + p_add_uses;
  end if;
  if p_max_uses is not null then
    v_max := p_max_uses;
  end if;
  v_max := greatest(1, least(100000, v_max));

  v_label := case when p_label is null then v_row.label
                  else nullif(left(btrim(p_label), 80), '') end;

  v_exp := case when coalesce(p_clear_expires, false) then null
                when p_expires_at is not null then p_expires_at
                else v_row.expires_at end;

  update public.mushim_invite_codes
     set max_uses   = v_max,
         active     = coalesce(p_active, active),
         label      = v_label,
         expires_at = v_exp
   where id = p_id
   returning * into v_row;

  return jsonb_build_object('ok', true, 'id', v_row.id, 'code', v_row.code, 'label', v_row.label,
                            'maxUses', v_row.max_uses, 'usedCount', v_row.used_count,
                            'active', v_row.active, 'expiresAt', v_row.expires_at);
end;
$$;

-- ------------------------------------------------------- accounts (2026-12-21) --
create or replace function public.mushim_admin_accounts(
  p_query  text default null,
  p_filter text default 'all'   -- all | forest | none
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_q      text := nullif(lower(btrim(coalesce(p_query, ''))), '');
  v_filter text := lower(btrim(coalesce(p_filter, 'all')));
  v_counts jsonb;
  v_accounts jsonb;
begin
  if not public.is_chomedicine_team() then
    raise exception 'mushim admin: not a CHOMEDICINE team account' using errcode = '42501';
  end if;
  if v_filter not in ('all', 'forest', 'none') then
    v_filter := 'all';
  end if;

  with base as (
    select
      u.id                              as user_id,
      coalesce(u.email, '')             as email,
      coalesce(
        nullif(btrim(p.nickname), ''),
        (select nullif(btrim(fm.name), '')
           from public.mushim_forest_members fm
          where fm.user_id = u.id
          order by fm.joined_at asc
          limit 1),
        ''
      )                                 as nickname,
      p.friend_code                     as friend_code,
      u.created_at                      as created_at,
      u.last_sign_in_at                 as last_sign_in_at,
      lower(coalesce(u.email, '')) = any (array[
        'nprc26@gmail.com', 'info@chomedicine.com', 'chomeagent@gmail.com', 'chomedicine@gmail.com'
      ])                                as is_team,
      exists (select 1 from public.mushim_bans b where b.user_id = u.id) as restricted,
      (select b.reason from public.mushim_bans b where b.user_id = u.id) as restricted_reason,
      coalesce((select sum(bp.points) from public.mushim_breath_points bp
                 where bp.user_id = u.id), 0) as total_points,
      coalesce((select sum(bp.points) from public.mushim_breath_points bp
                 where bp.user_id = u.id and bp.day = current_date), 0) as today_points,
      (select count(*) from public.mushim_breath_points bp where bp.user_id = u.id) as sessions,
      coalesce((
        select jsonb_agg(jsonb_build_object(
                 'id',       f.id,
                 'code',     f.code,
                 'name',     f.name,
                 'active',   f.active,
                 'role',     case when f.owner_id = u.id then 'owner' else 'member' end,
                 'joinedAt', fm.joined_at
               ) order by fm.joined_at asc)
          from public.mushim_forest_members fm
          join public.mushim_forests f on f.id = fm.forest_id
         where fm.user_id = u.id
      ), '[]'::jsonb)                   as forests
    from auth.users u
    left join public.mushim_profiles p on p.user_id = u.id
  ),
  shaped as (
    select
      b.*,
      jsonb_array_length(b.forests)     as forest_count,
      coalesce((
        select jsonb_agg(x ->> 'name' order by x ->> 'joinedAt' asc)
          from jsonb_array_elements(b.forests) x
         where coalesce(x ->> 'name', '') <> ''
      ), '[]'::jsonb)                   as forest_names,
      lower(concat_ws(' ',
        b.email,
        b.nickname,
        coalesce(b.friend_code, ''),
        coalesce((select string_agg(x ->> 'name', ' ' order by x ->> 'joinedAt' asc)
                    from jsonb_array_elements(b.forests) x
                   where coalesce(x ->> 'name', '') <> ''), ''),
        coalesce((select string_agg(x ->> 'code', ' ' order by x ->> 'joinedAt' asc)
                    from jsonb_array_elements(b.forests) x
                   where coalesce(x ->> 'code', '') <> ''), '')
      ))                                as haystack
    from base b
  )
  select
    jsonb_build_object(
      'total',      (select count(*) from shaped),
      'inForest',   (select count(*) from shaped where forest_count > 0),
      'noForest',   (select count(*) from shaped where forest_count = 0),
      'restricted', (select count(*) from shaped where restricted),
      'team',       (select count(*) from shaped where is_team),
      'matched',    (select count(*) from shaped s
                      where (v_q is null or s.haystack like '%' || v_q || '%')
                        and (v_filter = 'all'
                             or (v_filter = 'forest' and s.forest_count > 0)
                             or (v_filter = 'none'   and s.forest_count = 0)))
    ),
    coalesce((
      select jsonb_agg(jsonb_build_object(
               'userId',           s.user_id,
               'email',            s.email,
               'nickname',         s.nickname,
               'friendCode',       s.friend_code,
               'createdAt',        s.created_at,
               'lastSignInAt',     s.last_sign_in_at,
               'forestCount',      s.forest_count,
               'forestNames',      s.forest_names,
               'forests',          s.forests,
               'totalPoints',      s.total_points,
               'todayPoints',      s.today_points,
               'sessions',         s.sessions,
               'isRestricted',     s.restricted,
               'restrictedReason', s.restricted_reason,
               'isTeam',           s.is_team,
               'isInForest',       s.forest_count > 0
             ) order by s.created_at desc)
        from shaped s
       where (v_q is null or s.haystack like '%' || v_q || '%')
         and (v_filter = 'all'
              or (v_filter = 'forest' and s.forest_count > 0)
              or (v_filter = 'none'   and s.forest_count = 0))
    ), '[]'::jsonb)
  into v_counts, v_accounts;

  return jsonb_build_object('counts', v_counts, 'accounts', v_accounts);
end;
$$;

-- ------------------------------------------------------------- grants ------
-- Staff only: the browser key is anon, so nothing here is reachable without a team JWT.
do $$
declare
  v_fn text;
begin
  for v_fn in
    select p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')'
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('mushim_admin_metrics', 'mushim_admin_forests', 'mushim_admin_reports',
                         'mushim_admin_set_report_status', 'mushim_admin_remove_member',
                         'mushim_admin_close_forest', 'mushim_admin_set_forest_active',
                         'mushim_admin_ban_user', 'mushim_admin_unban_user',
                         'mushim_admin_codes', 'mushim_admin_create_code',
                         'mushim_admin_set_code_active', 'mushim_admin_upsert_code',
                         'mushim_admin_update_code', 'mushim_admin_accounts')
  loop
    execute format('revoke all on function public.%s from public, anon', v_fn);
    execute format('grant execute on function public.%s to authenticated', v_fn);
  end loop;
end $$;
