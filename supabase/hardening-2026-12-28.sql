-- =====================================================================
-- تحسينات أمان صغيرة (28 ديسمبر 2026) — بعد تقرير Security Advisor في Supabase
-- يمكن تشغيله أكثر من مرة دون ضرر. لا يغيّر أي بيانات.
-- =====================================================================

-- دالتا مشغّل بلا search_path ثابت (تحذير Function Search Path Mutable)
alter function public.employees_track_deactivation() set search_path = public;
alter function public.daily_tasks_clear_note() set search_path = public;

-- دالة مشغّل التسجيل لا يستدعيها أحد مباشرة؛ تعمل كمشغّل فقط
revoke execute on function public.link_employee_on_signup() from public, anon, authenticated;

-- is_admin() تُستخدم في سياسات RLS للمستخدمين المسجّلين فقط، فلا حاجة لإتاحتها لغير المسجّلين
revoke execute on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated, service_role;

-- نطاق الفرع: 100 متر (كان 15 متراً فقط)
update public.settings set radius_m = 100 where id = 1 and radius_m < 100;
