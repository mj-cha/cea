-- ============================================================================
-- CEA (주식회사 씨이에이) ESG 플랫폼 정식 관계형 DB 스키마 v2.0 (2026-12-01)
-- 대상: Supabase PostgreSQL (SQL Editor에 전체 붙여넣기 후 [Run] 실행)
-- 특징: 8개 핵심 테이블 + 역할별 RLS 보안 + Auth 자동 프로필 생성 + 20개 과정 시드
-- ============================================================================

-- 1. 계약 법인 마스터
create table if not exists public.corporations (
  id text primary key,
  code text not null unique,
  name text not null,
  biz_no text not null default '',
  manager_name text not null default '',
  manager_email text not null default '',
  manager_phone text not null default '',
  plan_name text not null default '',
  seat_limit integer not null default 50,
  auto_open_enabled boolean not null default true,
  integration_status text not null default '연동 정상',
  contract_period text not null default '',
  created_at timestamptz not null default now()
);

-- 2. 회원 프로필 (Supabase Auth auth.users 연동)
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null unique,
  name text not null default '',
  corp_id text references public.corporations(id) on delete set null,
  department text not null default '',
  role text not null default 'learner' check (role in ('admin', 'corp_manager', 'instructor', 'learner')),
  status text not null default '활성',
  joined_at date not null default current_date,
  created_at timestamptz not null default now()
);

-- 3. 교육 과정 마스터 (직무 8 + HMC·EcoVadis 12)
create table if not exists public.courses (
  id text primary key,
  track text not null default 'core' check (track in ('core', 'hmc-ecovadis')),
  level text not null default '실무',
  title text not null,
  esg_domain text,
  topic text,
  hmc_code text,
  ecovadis_code text,
  priority text,
  duration_min integer not null default 60,
  pass_rate integer not null default 80,
  video_source_type text not null default 'youtube' check (video_source_type in ('youtube', 'vimeo', 'mp4')),
  video_url text not null default '',
  drive_material_url text not null default '',
  cover_url text,
  updated_at date not null default current_date
);

-- 4. 법인별 계약 배정 과정 매핑
create table if not exists public.corp_courses (
  corp_id text not null references public.corporations(id) on delete cascade,
  course_id text not null references public.courses(id) on delete cascade,
  opened_at timestamptz not null default now(),
  primary key (corp_id, course_id)
);

-- 5. 수강생별 진도율·수료 원장 (동시 수정 덮어쓰기 방지)
create table if not exists public.enrollments (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  course_id text not null references public.courses(id) on delete cascade,
  progress_pct integer not null default 0 check (progress_pct between 0 and 100),
  completed_at date,
  last_watched_at timestamptz not null default now(),
  unique (user_id, course_id)
);

-- 6. 공식 수료증 원장 (평가 증빙 코드 스냅샷 보존)
create table if not exists public.certificates (
  id bigint generated always as identity primary key,
  cert_no text not null unique,
  enrollment_id bigint references public.enrollments(id) on delete set null,
  user_id uuid not null references public.profiles(id) on delete cascade,
  corp_id text references public.corporations(id) on delete set null,
  course_id text not null references public.courses(id) on delete cascade,
  hmc_code text,
  ecovadis_code text,
  issued_at date not null default current_date,
  verify_token uuid not null default gen_random_uuid() unique,
  unique (user_id, course_id)
);

-- 7. 과정별 Q&A
create table if not exists public.course_qnas (
  id text primary key,
  course_id text not null references public.courses(id) on delete cascade,
  user_id uuid references public.profiles(id) on delete set null,
  author_name text not null default '',
  author_email text not null default '',
  corp_name text not null default '',
  question text not null,
  answer text not null default '',
  status text not null default '답변대기' check (status in ('답변대기', '답변완료')),
  created_at date not null default current_date,
  answered_at timestamptz
);

-- 8. 관리자 감사 로그
create table if not exists public.audit_logs (
  id text primary key,
  admin_id uuid references public.profiles(id) on delete set null,
  admin_name text not null default 'CEA 총괄관리자',
  action_type text not null,
  target text not null default '',
  detail text not null default '',
  created_at timestamptz not null default now()
);

-- 기존 상담 접수 테이블 보안 컬럼 보강
alter table if exists public.cea_consult_requests
  add column if not exists privacy_agreed boolean not null default true,
  add column if not exists privacy_agreed_at timestamptz not null default now();

-- ============================================================================
-- 보안 헬퍼 함수 & Auth 회원가입 자동 프로필 트리거
-- ============================================================================
create or replace function public.is_cea_admin()
returns boolean
language sql
security definer
stable
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin'
  );
$$;

create or replace function public.current_user_corp_id()
returns text
language sql
security definer
stable
set search_path = public
as $$
  select corp_id from public.profiles where id = auth.uid() limit 1;
$$;

create or replace function public.current_user_role()
returns text
language sql
security definer
stable
set search_path = public
as $$
  select role from public.profiles where id = auth.uid() limit 1;
$$;

create or replace function public.handle_new_auth_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text := lower(coalesce(new.email, ''));
  v_role text := case
    when v_email in ('admin@cea.co.kr', 'mj.cha@cea.co.kr') then 'admin'
    when v_email in ('manager@cea.co.kr', 'edu@cea.co.kr') then 'corp_manager'
    else 'learner'
  end;
begin
  insert into public.profiles (id, email, name, corp_id, department, role)
  values (
    new.id,
    v_email,
    coalesce(new.raw_user_meta_data->>'name', split_part(v_email, '@', 1)),
    'corp-1',
    case when v_role = 'admin' then '경영총괄 · ESG컨설팅본부' else '수강생' end,
    v_role
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created_cea on auth.users;
create trigger on_auth_user_created_cea
  after insert on auth.users
  for each row execute function public.handle_new_auth_user();

-- ============================================================================
-- 행 단위 보안 (RLS) 정책
-- ============================================================================
alter table public.corporations enable row level security;
alter table public.profiles enable row level security;
alter table public.courses enable row level security;
alter table public.corp_courses enable row level security;
alter table public.enrollments enable row level security;
alter table public.certificates enable row level security;
alter table public.course_qnas enable row level security;
alter table public.audit_logs enable row level security;

-- courses: 누구나 조회, 관리자만 수정
drop policy if exists "courses_public_read" on public.courses;
create policy "courses_public_read" on public.courses for select using (true);
drop policy if exists "courses_admin_write" on public.courses;
create policy "courses_admin_write" on public.courses for all using (public.is_cea_admin()) with check (public.is_cea_admin());

-- corporations & corp_courses: 인증 사용자 조회(전용 링크 포함), 관리자만 수정
drop policy if exists "corporations_read" on public.corporations;
create policy "corporations_read" on public.corporations for select using (auth.role() = 'authenticated');
drop policy if exists "corporations_admin_write" on public.corporations;
create policy "corporations_admin_write" on public.corporations for all using (public.is_cea_admin()) with check (public.is_cea_admin());

drop policy if exists "corp_courses_read" on public.corp_courses;
create policy "corp_courses_read" on public.corp_courses for select using (auth.role() = 'authenticated');
drop policy if exists "corp_courses_admin_write" on public.corp_courses;
create policy "corp_courses_admin_write" on public.corp_courses for all using (public.is_cea_admin()) with check (public.is_cea_admin());

-- profiles: 본인 + 자사 담당자 + 관리자 조회 / 관리자 수정
drop policy if exists "profiles_read_scoped" on public.profiles;
create policy "profiles_read_scoped" on public.profiles for select using (
  id = auth.uid()
  or public.is_cea_admin()
  or (public.current_user_role() = 'corp_manager' and corp_id = public.current_user_corp_id())
);
drop policy if exists "profiles_admin_write" on public.profiles;
create policy "profiles_admin_write" on public.profiles for all using (public.is_cea_admin()) with check (public.is_cea_admin());

-- enrollments: 본인 + 자사 담당자 + 관리자 조회 / 본인 진도 갱신 + 관리자 전체
drop policy if exists "enrollments_read_scoped" on public.enrollments;
create policy "enrollments_read_scoped" on public.enrollments for select using (
  user_id = auth.uid()
  or public.is_cea_admin()
  or (
    public.current_user_role() = 'corp_manager'
    and exists (select 1 from public.profiles p where p.id = enrollments.user_id and p.corp_id = public.current_user_corp_id())
  )
);
drop policy if exists "enrollments_self_update" on public.enrollments;
create policy "enrollments_self_update" on public.enrollments for update using (user_id = auth.uid() or public.is_cea_admin()) with check (user_id = auth.uid() or public.is_cea_admin());
drop policy if exists "enrollments_admin_insert" on public.enrollments;
create policy "enrollments_admin_insert" on public.enrollments for insert with check (user_id = auth.uid() or public.is_cea_admin());

-- certificates: 본인 + 자사 담당자 + 관리자 조회 / 본인 수료 시 발급 + 관리자 전체
drop policy if exists "certificates_read_scoped" on public.certificates;
create policy "certificates_read_scoped" on public.certificates for select using (
  user_id = auth.uid()
  or public.is_cea_admin()
  or (public.current_user_role() = 'corp_manager' and corp_id = public.current_user_corp_id())
);
drop policy if exists "certificates_insert_scoped" on public.certificates;
create policy "certificates_insert_scoped" on public.certificates for insert with check (user_id = auth.uid() or public.is_cea_admin());

-- course_qnas: 인증 사용자 조회/작성, 관리자 답변 수정
drop policy if exists "qnas_read_auth" on public.course_qnas;
create policy "qnas_read_auth" on public.course_qnas for select using (auth.role() = 'authenticated');
drop policy if exists "qnas_insert_auth" on public.course_qnas;
create policy "qnas_insert_auth" on public.course_qnas for insert with check (auth.role() = 'authenticated');
drop policy if exists "qnas_admin_update" on public.course_qnas;
create policy "qnas_admin_update" on public.course_qnas for update using (public.is_cea_admin()) with check (public.is_cea_admin());

-- audit_logs: 관리자 전용
drop policy if exists "audit_logs_admin_all" on public.audit_logs;
create policy "audit_logs_admin_all" on public.audit_logs for all using (public.is_cea_admin()) with check (public.is_cea_admin());

-- 권한 부여
grant usage on schema public to anon, authenticated;
grant select on public.courses to anon, authenticated;
grant select, insert, update, delete on public.corporations, public.profiles, public.courses, public.corp_courses, public.enrollments, public.certificates, public.course_qnas, public.audit_logs to authenticated;
grant usage, select on all sequences in schema public to anon, authenticated;

-- ============================================================================
-- 초기 시드 데이터 (4개 법인 · 20개 교육 과정 · 법인별 배정)
-- ============================================================================
insert into public.corporations (id, code, name, biz_no, manager_name, manager_email, manager_phone, plan_name, seat_limit, contract_period)
values
  ('corp-1', 'cea', '주식회사 씨이에이(CEA)', '101-86-00001', 'CEA 총괄관리자', 'admin@cea.co.kr', '02-6950-0000', 'CEA 본사 · 전 과정 마스터', 100, '2026.01.01 ~ 2099.12.31'),
  ('corp-2', 'cea-academy', '주식회사 씨이에이(CEA) 기업교육원', '101-86-00001', 'CEA 교육운영팀', 'manager@cea.co.kr', '02-6950-0001', '기업 연간 단체과정', 50, '2026.01.01 ~ 2026.12.31'),
  ('corp-3', 'cea-advisory', '주식회사 씨이에이(CEA) ESG자문센터', '101-86-00001', 'CEA 수석컨설턴트', 'advisory@cea.co.kr', '02-6950-0002', 'Business 전환금융·기후공시 패키지', 50, '2026.03.01 ~ 2027.02.28'),
  ('corp-4', 'hmc-partner', '현대차·EcoVadis 협력사 필수 교육 트랙', '101-86-00001', 'CEA 공급망ESG팀', 'edu@cea.co.kr', '02-6950-0003', 'HMC·EcoVadis 2026 필수 12개 과정 패키지', 200, '2026.01.01 ~ 2026.12.31')
on conflict (id) do nothing;

insert into public.courses (id, track, level, title, esg_domain, topic, hmc_code, ecovadis_code, priority, duration_min, cover_url)
values
  ('board-valueup', 'core', '실무', 'RE100 이행 전략과 PPA · REC 조달 및 전환금융 실무', null, null, null, null, null, 90, 'course-covers/board-valueup.png'),
  ('rating-upgrade', 'core', '심화', 'K-택소노미 적합성 평가와 녹색·전환금융 · ESG 투자 전략', null, null, null, null, null, 120, 'course-covers/rating-upgrade.png'),
  ('startup-esg-course', 'core', '실무', '스타트업 · 환경벤처를 위한 ESG 경영과 VC/임팩트 투자유치', null, null, null, null, null, 105, 'course-covers/startup-esg-course.png'),
  ('ghg-scope3', 'core', '실무', 'Scope 1~3 탄소회계 및 제품 탄소발자국(PCF · EU CBAM) 산정', null, null, null, null, null, 110, 'course-covers/ghg-scope3.png'),
  ('issb-kssb', 'core', '심화', 'TCFD 기후 시나리오 분석 및 IFRS S2 · KSSB 재무영향 정량화', null, null, null, null, null, 95, 'course-covers/issb-kssb.png'),
  ('supply-chain-dd', 'core', '실무', '글로벌 공급망 ESG 실사(CSDDD · CBAM)와 Green Procurement', null, null, null, null, null, 100, 'course-covers/supply-chain-dd.png'),
  ('esg-101', 'core', '입문', '전사 ESG 관리체계 수립 및 연결 데이터 내부통제 실무', null, null, null, null, null, 80, 'course-covers/esg-101.png'),
  ('report-writing', 'core', '실무', 'Real Value 화폐화 측정과 지속가능경영보고서 · AA1000 검증', null, null, null, null, null, 90, null),
  ('hmc-env-energy', 'hmc-ecovadis', '입문', '기후변화 및 에너지 절약 교육', '환경(E)', '에너지', 'Q6.1', 'ENV312', '우선', 45, 'course-covers/hmc-env-energy.png'),
  ('hmc-env-waste', 'hmc-ecovadis', '입문', '폐기물 감소 및 분류에 대한 교육', '환경(E)', '폐기물', 'Q10.2', 'ENV3549', '우선', 45, 'course-covers/hmc-env-waste.png'),
  ('hmc-soc-diversity', 'hmc-ecovadis', '입문', '다양성, 차별 및 괴롭힘 교육', '사회(S)', '인권', 'Q1.3', 'LAB3601', '정규', 45, 'course-covers/hmc-soc-diversity.png'),
  ('hmc-soc-child-labor', 'hmc-ecovadis', '입문', '아동 노동 방지 교육', '사회(S)', '인권', 'Q1.9', 'LAB3510', '정규', 40, 'course-covers/hmc-soc-child-labor.png'),
  ('hmc-soc-security-hr', 'hmc-ecovadis', '실무', '보안업체 인권 교육', '사회(S)', '인권', 'Q1.8', null, '우선', 40, 'course-covers/hmc-soc-security-hr.png'),
  ('hmc-soc-conflict-minerals', 'hmc-ecovadis', '실무', '분쟁광물 책임광물 교육', '사회(S)', '공급망', 'Q2.8', null, '정규', 50, 'course-covers/hmc-soc-conflict-minerals.png'),
  ('hmc-soc-supplier-hr-env', 'hmc-ecovadis', '실무', '협력사 인권 및 환경 교육', '사회(S)', '공급망', 'Q2.4', 'SUP300', '최우선', 60, 'course-covers/hmc-soc-supplier-hr-env.png'),
  ('hmc-soc-ohs', 'hmc-ecovadis', '입문', '임직원 안전보건 교육', '사회(S)', '안전', 'Q4.3', 'LAB310', '정규', 50, 'course-covers/hmc-soc-ohs.png'),
  ('hmc-soc-hazardous', 'hmc-ecovadis', '실무', '유해물질(화학물질) 관리 교육', '사회(S)', '안전', null, 'ENV3528', '우선', 50, 'course-covers/hmc-soc-hazardous.png'),
  ('hmc-gov-anticorruption', 'hmc-ecovadis', '입문', '부패 및 뇌물수수 불공정 거래 방지 교육', '거버넌스(G)', '윤리', 'Q3.4', 'FB3102', '우선', 50, 'course-covers/hmc-gov-anticorruption.png'),
  ('hmc-gov-infosec', 'hmc-ecovadis', '입문', '정보 보안 교육', '거버넌스(G)', '보안', 'Q3.7', 'FB3301', '정규', 45, 'course-covers/hmc-gov-infosec.png'),
  ('hmc-gov-ai-ethics', 'hmc-ecovadis', '실무', 'AI 윤리 및 인권 침해 교육(시범문항)', '거버넌스(G)', 'AI', 'Q11.5', null, '시범', 40, 'course-covers/hmc-gov-ai-ethics.png')
on conflict (id) do nothing;

-- corp-1(본사 마스터): 전 과정 20개 배정 / corp-4(현대차·EcoVadis): 필수 12개 배정
insert into public.corp_courses (corp_id, course_id)
select 'corp-1', id from public.courses
on conflict do nothing;

insert into public.corp_courses (corp_id, course_id)
select 'corp-4', id from public.courses where track = 'hmc-ecovadis'
on conflict do nothing;
