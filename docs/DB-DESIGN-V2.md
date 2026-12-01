# CEA ESG 플랫폼 정식 관계형 DB 설계서 (v2.0)

- 작성일: 2026-12-01
- 대상: `www.cea.co.kr` ↔ Supabase PostgreSQL (`usirmfzwcetzfjjoogtt`)
- 목적: 현재 임시 MVP 구조(`cea_lms_store` JSON 통저장 1행)를 **기업 단체 수강·동시 진도 기록·수료증 진위 검증·역할별 보안(RLS)**이 가능한 정식 관계형 DB로 전환

---

## 1. 현재 DB 상태 진단 (AS-IS)

| 테이블 | 현재 역할 | 한계점 |
|---|---|---|
| `public.cea_lms_store` | 법인·수강생·진도율·수료증·Q&A·감사로그를 `id='main'` **JSON 1칸**에 통저장 | ① 수강생 2명이 동시에 진도 갱신 시 서로 덮어쓰기 위험 ② 기업 담당자가 자사 직원만 조회하는 행 단위 보안(RLS) 불가 ③ 수료증 번호 단건 검증·HMC/EcoVadis 코드별 통계 불가 |
| `public.cea_consult_requests` | 홈페이지 상담 신청 접수 | 정상(컬럼 구조 양호, `migration_20261127_rls_hardening.sql` 적용 시 보안 완성) |

---

## 2. 정식 관계형 DB 구조 (TO-BE · 8개 핵심 테이블)

```mermaid
erDiagram
    corporations ||--o{ profiles : "소속 임직원"
    corporations ||--o{ corp_courses : "계약 과정"
    courses ||--o{ corp_courses : "배정"
    profiles ||--o{ enrollments : "수강"
    courses ||--o{ enrollments : "과정"
    enrollments ||--o| certificates : "수료증 발급"
    profiles ||--o{ course_qnas : "질문"
    courses ||--o{ course_qnas : "대상 과정"
```

### 테이블 상세 명세

| # | 테이블명 | 핵심 컬럼 | 역할 및 비즈니스 가치 |
|---|---|---|---|
| 1 | `corporations` | `id`, `code`(UNIQUE 슬러그), `name`, `biz_no`, `manager_email`, `plan_name`, `seat_limit`, `auto_open_enabled`, `contract_start`, `contract_end` | 계약 법인 마스터 (`#apply?corp=hmc-partner` 전용 링크 기준) |
| 2 | `profiles` | `id`(FK → `auth.users`), `email`, `name`, `corp_id`, `department`, `role`(`admin`/`corp_manager`/`instructor`/`learner`), `status` | Supabase Auth 실인증 계정과 1:1 연결되는 회원 원장 |
| 3 | `courses` | `id`(예: `hmc-soc-supplier-hr-env`), `track`(`core`/`hmc-ecovadis`), `level`, `title`, `esg_domain`, `hmc_code`, `ecovadis_code`, `priority`, `duration_min`, `pass_rate`, `video_type`, `video_url`, `material_url`, `cover_url` | 직무 8 + HMC·EcoVadis 12 과정 마스터 (표지·영상·교안 실시간 관리) |
| 4 | `corp_courses` | `corp_id`, `course_id`, `opened_at` (복합 PK) | 기업별 계약 배정 과정 (전용 폼 등록 시 자동 오픈 대상) |
| 5 | `enrollments` | `id`, `user_id`, `course_id`, `progress_pct`(0~100), `last_watched_at`, `completed_at` (UNIQUE `user_id, course_id`) | 수강생별 진도율·수료 상태 (**동시 시청 덮어쓰기 원천 차단**) |
| 6 | `certificates` | `id`, `cert_no`(UNIQUE `CEA-2026-XXXX`), `enrollment_id`, `user_id`, `corp_id`, `course_id`, `hmc_code`, `ecovadis_code`, `issued_at`, `verify_token` | **평가 증빙용 수료증 원장** (발급 시점의 HMC/EcoVadis 코드 스냅샷 보존 + 향후 QR 진위 조회 지원) |
| 7 | `course_qnas` | `id`, `course_id`, `user_id`, `question`, `answer`, `status`, `created_at`, `answered_at` | 과정별 수강생 질의응답 |
| 8 | `consult_requests` & `audit_logs` | 상담 접수(기존 테이블 유지) + 감사 로그(`admin_id`, `action_type`, `target`, `detail`, `created_at`) | 영업 리드 관리 + 수료증 일괄 발급·권한 변경 이력 추적 |

---

## 3. 역할별 보안 정책 (Supabase RLS 설계)

| 역할 (`profiles.role`) | 조회(SELECT) | 수정·쓰기(INSERT/UPDATE) |
|---|---|---|
| **비로그인 방문자 (`anon`)** | `courses` 공개 목록만 조회 | `consult_requests` 상담 접수 INSERT만 허용 |
| **수강생 (`learner`)** | 본인 `profiles`, 본인 `enrollments`, 본인 `certificates`, 본인 `course_qnas`만 | 본인 `enrollments.progress_pct` 갱신, `course_qnas` 질문 작성 |
| **기업 교육담당자 (`corp_manager`)** | **자기 회사(`corp_id`) 소속 임직원**의 `enrollments`·`certificates`만 | 자사 소속 신규 수강 신청 승인(선택) |
| **CEA 총괄관리자 (`admin`)** | 전체 테이블 조회 | 전체 관리(과정·법인·권한·Q&A 답변·수료증 일괄 발급·상담 관리) |

---

## 4. 단계적 전환 로드맵 (무중단 마이그레이션)

1. **Phase 1 (SQL 스키마 생성 & 시드 이관)**: Supabase SQL Editor에 8개 테이블 + RLS 정책 생성, 기존 20개 과정·4개 법인 시드 적재, `admin@cea.co.kr`·`mj.cha@cea.co.kr`에 `admin` 역할 부여.
2. **Phase 2 (핵심 4대 흐름 실테이블 연동)**: `lms-store.ts`를 `cea_lms_store` JSON 통저장 대신 `courses` · `corporations` · `enrollments` · `certificates` 개별 API 호출로 전환.
3. **Phase 3 (수료증 진위 검증 & HRD 환급 확장)**: `certificates.verify_token` 기반 수료증 진위 확인 링크(`#verify?no=CEA-2026-XXXX`) 및 고용보험 환급용 학습 로그 확장.
