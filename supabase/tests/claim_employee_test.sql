-- ============================================================
--  اختبار ربط حساب الدخول بسجل الموظف. شغّله بعد claim_employee.sql.
--  كل شيء هنا يحدث داخل معاملة تُلغى في النهاية (raise exception)،
--  فلا تبقى أي بيانات اختبار في قاعدة البيانات. النتائج تظهر في رسالة الخطأ.
-- ============================================================
do $$
declare
  u_new    uuid := gen_random_uuid();   -- موظف أضافه المدير، وبريد حسابه مؤكد بأحرف مختلطة
  u_unconf uuid := gen_random_uuid();   -- البريد نفسه غير مؤكد بعد
  u_gone   uuid := gen_random_uuid();   -- موظف معطّل
  u_taken  uuid := gen_random_uuid();   -- يملك سجلاً مربوطاً أصلاً ببريد مختلف
  u_dup    uuid := gen_random_uuid();   -- حساب بالبريد نفسه المكتوب في السجل المربوط
  u_stray  uuid := gen_random_uuid();   -- حساب بلا سجل موظف
  u_linked uuid := gen_random_uuid();   -- حساب مربوط أصلاً بسجله
  res      json;
  msg      text;
  n        int;
  rep      text := '';
begin
  insert into auth.users (id, email, aud, role, email_confirmed_at, created_at, updated_at) values
    (u_new,    'Ali.New@Example.invalid',     'authenticated', 'authenticated', now(), now(), now()),
    (u_unconf, 'unconf@example.invalid',      'authenticated', 'authenticated', null,  now(), now()),
    (u_gone,   'gone@example.invalid',        'authenticated', 'authenticated', now(), now(), now()),
    (u_taken,  'taken-login@example.invalid', 'authenticated', 'authenticated', now(), now(), now()),
    (u_dup,    'taken@example.invalid',       'authenticated', 'authenticated', now(), now(), now()),
    (u_stray,  'stray@example.invalid',       'authenticated', 'authenticated', now(), now(), now()),
    (u_linked, 'linked@example.invalid',      'authenticated', 'authenticated', now(), now(), now());

  insert into public.employees (full_name, email, is_admin, is_active, work_start, work_end, grace_minutes, work_days) values
    ('اختبار جديد',      '  ali.new@example.invalid ', false, true,  '08:00', '20:00', 5, array[1,2,3,4,5,6,7]),
    ('اختبار غير مؤكد',  'unconf@example.invalid',     false, true,  '08:00', '20:00', 5, array[1,2,3,4,5,6,7]),
    ('اختبار معطّل',     'gone@example.invalid',       false, false, '08:00', '20:00', 5, array[1,2,3,4,5,6,7]);
  insert into public.employees (user_id, full_name, email, is_admin, is_active, work_start, work_end, grace_minutes, work_days) values
    (u_taken,  'اختبار مربوط',       'taken@example.invalid',  false, true, '08:00', '20:00', 5, array[1,2,3,4,5,6,7]),
    (u_linked, 'اختبار مربوط أصلاً', 'linked@example.invalid', false, true, '08:00', '20:00', 5, array[1,2,3,4,5,6,7]);

  -- C1: البريد غير المؤكد لا يربط شيئاً
  perform set_config('request.jwt.claims', json_build_object('sub', u_unconf, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_unconf::text, true);
  begin
    res := public.claim_my_employee();
    msg := 'no error';
  exception when others then
    msg := sqlerrm;
  end;
  select count(*) into n from public.employees where user_id = u_unconf;
  rep := rep || 'C1 unconfirmed_refused=' || (msg like '%غير مؤكد%' and n = 0)::text || E'\n';

  -- C2: البريد المؤكد يربط السجل غير المربوط، رغم اختلاف حالة الأحرف والمسافات
  perform set_config('request.jwt.claims', json_build_object('sub', u_new, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_new::text, true);
  res := public.claim_my_employee();
  rep := rep || 'C2 confirmed_linked=' || ((res->>'user_id')::uuid = u_new
              and exists (select 1 from public.employees where user_id = u_new and full_name = 'اختبار جديد'))::text || E'\n';

  -- C3: الاستدعاء الثاني يُعيد السجل نفسه دون ربط آخر
  res := public.claim_my_employee();
  select count(*) into n from public.employees where user_id = u_new;
  rep := rep || 'C3 second_call_same_row=' || ((res->>'user_id')::uuid = u_new and n = 1)::text || E'\n';

  -- C4: السجل المعطّل لا يُربط
  perform set_config('request.jwt.claims', json_build_object('sub', u_gone, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_gone::text, true);
  res := public.claim_my_employee();
  rep := rep || 'C4 inactive_not_claimed=' || (res is null
              and not exists (select 1 from public.employees where user_id = u_gone))::text || E'\n';

  -- C5: سجل مربوط أصلاً بحساب آخر لا يُنقل إلى حساب جديد
  perform set_config('request.jwt.claims', json_build_object('sub', u_dup, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_dup::text, true);
  res := public.claim_my_employee();
  rep := rep || 'C5 linked_row_not_taken=' || (res is null
              and (select user_id from public.employees where email = 'taken@example.invalid') = u_taken)::text || E'\n';

  -- C6: حساب بلا سجل موظف لا يحصل على شيء
  perform set_config('request.jwt.claims', json_build_object('sub', u_stray, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_stray::text, true);
  res := public.claim_my_employee();
  rep := rep || 'C6 stranger_gets_null=' || (res is null)::text || E'\n';

  -- C7: الحساب المربوط أصلاً يحصل على سجله
  perform set_config('request.jwt.claims', json_build_object('sub', u_linked, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_linked::text, true);
  res := public.claim_my_employee();
  rep := rep || 'C7 linked_gets_own_row=' || ((res->>'user_id')::uuid = u_linked)::text || E'\n';

  -- C8: بلا جلسة لا تعمل الدالة
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  begin
    res := public.claim_my_employee();
    msg := 'no error';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'C8 anonymous_refused=' || (msg like '%يجب تسجيل الدخول%')::text || E'\n';

  -- C9: الصلاحية للحسابات المسجّلة فقط
  rep := rep || 'C9 grants=' || (has_function_privilege('authenticated', 'public.claim_my_employee()', 'EXECUTE')
              and not has_function_privilege('anon', 'public.claim_my_employee()', 'EXECUTE'))::text || E'\n';

  raise exception 'CLAIM_EMPLOYEE_TESTS (لم يُحفظ شيء): %', E'\n' || rep;
end $$;
