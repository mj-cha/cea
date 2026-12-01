/**
 * CEA 플랫폼 Supabase v2 정식 관계형 테이블 어댑터
 * v2 테이블(courses, enrollments, certificates 등)이 존재하면 행 단위로 안전하게 동기화하고,
 * 아직 SQL 미적용 상태이면 기존 cea_lms_store 로 무중단 폴백한다.
 */
import { getSupabaseConfig } from "@/lib/supabase-client";
import type { CourseMediaConfig, VideoSourceType } from "@/lib/lms-types";

const AUTH_SESSION_KEY = "cea_supabase_auth_session_v1";
const TIMEOUT_MS = 8000;

function getAuthSession(): { accessToken: string; userId: string } | null {
  try {
    const raw = localStorage.getItem(AUTH_SESSION_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as { accessToken?: string; expiresAt?: number; user?: { id?: string } };
    if (parsed.accessToken && parsed.user?.id && (!parsed.expiresAt || parsed.expiresAt > Date.now())) {
      return { accessToken: parsed.accessToken, userId: parsed.user.id };
    }
  } catch {
    // 무시
  }
  return null;
}

function v2Headers(anonKey: string, extra?: Record<string, string>): Record<string, string> {
  const headers: Record<string, string> = {
    apikey: anonKey,
    "Content-Type": "application/json",
    ...extra,
  };
  const session = getAuthSession();
  if (session?.accessToken) headers.Authorization = `Bearer ${session.accessToken}`;
  else if (anonKey.startsWith("eyJ")) headers.Authorization = `Bearer ${anonKey}`;
  return headers;
}

async function v2Fetch(path: string, init?: RequestInit): Promise<Response | null> {
  const cfg = getSupabaseConfig();
  if (!cfg.isConnected) return null;
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), TIMEOUT_MS);
  try {
    const res = await fetch(`${cfg.url}/rest/v1/${path}`, {
      ...init,
      headers: v2Headers(cfg.anonKey, init?.headers as Record<string, string> | undefined),
      signal: ctrl.signal,
    });
    clearTimeout(timer);
    return res;
  } catch {
    clearTimeout(timer);
    return null;
  }
}

/** v2 관계형 courses 테이블에서 최신 과정 설정 조회 (테이블 없으면 null 반환) */
export async function pullCoursesV2(): Promise<Partial<CourseMediaConfig>[] | null> {
  const res = await v2Fetch("courses?select=id,video_source_type,video_url,drive_material_url,pass_rate,duration_min,updated_at");
  if (!res || !res.ok) return null;
  try {
    const rows = (await res.json()) as Array<{
      id: string;
      video_source_type?: VideoSourceType;
      video_url?: string;
      drive_material_url?: string;
      pass_rate?: number;
      duration_min?: number;
      updated_at?: string;
    }>;
    if (!Array.isArray(rows) || rows.length === 0) return null;
    return rows.map((r) => ({
      courseId: r.id,
      ...(r.video_source_type ? { videoSourceType: r.video_source_type } : {}),
      ...(r.video_url ? { videoUrl: r.video_url } : {}),
      ...(r.drive_material_url ? { driveMaterialUrl: r.drive_material_url } : {}),
      ...(typeof r.pass_rate === "number" ? { passRate: r.pass_rate } : {}),
      ...(typeof r.duration_min === "number" ? { durationMin: r.duration_min } : {}),
      ...(r.updated_at ? { updatedAt: r.updated_at } : {}),
    }));
  } catch {
    return null;
  }
}

/** 수강생 진도율 행 단위 Upsert (동시 수정 충돌 방지) */
export async function syncEnrollmentProgressV2(params: {
  courseId: string;
  progressPct: number;
  passRate: number;
  certNo?: string;
  hmcCode?: string;
  ecovadisCode?: string;
}): Promise<void> {
  const session = getAuthSession();
  if (!session) return;
  const completedAt = params.progressPct >= params.passRate ? new Date().toISOString().slice(0, 10) : null;
  const res = await v2Fetch("enrollments?on_conflict=user_id,course_id", {
    method: "POST",
    headers: { Prefer: "resolution=merge-duplicates,return=minimal" },
    body: JSON.stringify({
      user_id: session.userId,
      course_id: params.courseId,
      progress_pct: params.progressPct,
      completed_at: completedAt,
      last_watched_at: new Date().toISOString(),
    }),
  });
  if (res?.ok && completedAt && params.certNo) {
    await v2Fetch("certificates?on_conflict=user_id,course_id", {
      method: "POST",
      headers: { Prefer: "resolution=ignore-duplicates,return=minimal" },
      body: JSON.stringify({
        cert_no: params.certNo,
        user_id: session.userId,
        course_id: params.courseId,
        hmc_code: params.hmcCode ?? null,
        ecovadis_code: params.ecovadisCode ?? null,
        issued_at: completedAt,
      }),
    });
  }
}

/** 관리자 과정 미디어 설정 행 단위 업데이트 */
export async function syncCourseMediaV2(
  courseId: string,
  patch: { videoSourceType: VideoSourceType; videoUrl: string; driveMaterialUrl: string; passRate: number },
): Promise<void> {
  await v2Fetch(`courses?id=eq.${encodeURIComponent(courseId)}`, {
    method: "PATCH",
    headers: { Prefer: "return=minimal" },
    body: JSON.stringify({
      video_source_type: patch.videoSourceType,
      video_url: patch.videoUrl,
      drive_material_url: patch.driveMaterialUrl,
      pass_rate: patch.passRate,
      updated_at: new Date().toISOString().slice(0, 10),
    }),
  });
}
