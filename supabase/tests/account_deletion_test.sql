-- ============================================================
--  اختبار delete_my_account. شغّله بعد account_deletion.sql.
--  كل شيء هنا يحدث داخل معاملة واحدة تُلغى في النهاية (raise exception)،
--  فلا تبقى أي بيانات اختبار في قاعدة البيانات. النتائج تظهر في رسالة الخطأ.
-- ============================================================
do $$
declare
  u1  uuid := gen_random_uuid();   -- موظف عادي
  u2  uuid := gen_random_uuid();   -- مدير
  u3  uuid := gen_random_uuid();   -- مدير ثانٍ
  id1 uuid;
  rr  text;
  rep text := '';
  r   record;
  n   int;
begin
  -- داخل هذه المعاملة فقط: نجعل الاختبار يبدأ بمدير واحد (u2)
  update public.employees set is_admin = false where is_admin;

  insert into auth.users (id, email, aud, role, created_at, updated_at) values
    (u1, 'test-del-e@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (u2, 'test-del-a@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (u3, 'test-del-b@example.invalid', 'authenticated', 'authenticated', now(), now());

  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (u1, 'اختبار موظف', 'test-del-e@example.invalid', false, true)
    returning id into id1;
  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (u2, 'اختبار مدير', 'test-del-a@example.invalid', true, true);

  insert into public.leave_requests (employee_id, start_date, end_date, reason)
    values (id1, date '2026-12-10', date '2026-12-11', 'سبب اختبار');

  -- T1: موظف يحذف حسابه: يُجهَّل سجله، ويُمسح سبب إجازته، ويُحذف تسجيل دخوله
  perform set_config('request.jwt.claims', json_build_object('sub', u1, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u1::text, true);
  perform public.delete_my_account();
  select full_name, user_id, is_active into r from public.employees where id = id1;
  rep := rep || 'T1 anonymized=' || (r.full_name = 'حساب محذوف' and r.user_id is null and r.is_active = false)::text;
  select count(*) into n from auth.users where id = u1;
  rep := rep || ' login_removed=' || (n = 0)::text || E'\n';
  select reason into rr from public.leave_requests where employee_id = id1;
  rep := rep || 'T1 leave_reason_cleared=' || (rr = '')::text || E'\n';

  -- T2: المدير الوحيد لا يستطيع حذف حسابه
  perform set_config('request.jwt.claims', json_build_object('sub', u2, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u2::text, true);
  begin
    perform public.delete_my_account();
    rep := rep || 'T2 blocked=false' || E'\n';
  exception when others then
    rep := rep || 'T2 blocked=' || (sqlerrm like '%المدير الوحيد%')::text || E'\n';
  end;
  select count(*) into n from auth.users where id = u2;
  rep := rep || 'T2 login_kept=' || (n = 1)::text || E'\n';

  -- T3: بعد إضافة مدير ثانٍ يُسمح للمدير الأول بالحذف
  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (u3, 'مدير ثانٍ', 'test-del-b@example.invalid', true, true);
  perform public.delete_my_account();
  select count(*) into n from auth.users where id = u2;
  rep := rep || 'T3 deleted=' || (n = 0)::text || E'\n';

  -- T4: بدون تسجيل دخول لا تُنفَّذ العملية
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  begin
    perform public.delete_my_account();
    rep := rep || 'T4 blocked=false' || E'\n';
  exception when others then
    rep := rep || 'T4 blocked=' || (sqlerrm like '%يجب تسجيل الدخول%')::text || E'\n';
  end;

  -- T5: الآن u3 هو المدير الوحيد، فلا يستطيع الحذف
  perform set_config('request.jwt.claims', json_build_object('sub', u3, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u3::text, true);
  begin
    perform public.delete_my_account();
    rep := rep || 'T5 blocked=false' || E'\n';
  exception when others then
    rep := rep || 'T5 blocked=' || (sqlerrm like '%المدير الوحيد%')::text || E'\n';
  end;

  raise exception 'DELETE_ACCOUNT_TESTS (لم يُحفظ شيء): %', E'\n' || rep;
end $$;
