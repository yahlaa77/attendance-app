-- ============================================================
--  اختبار أدوات المدير (تصحيح الحضور وسجل التغييرات). شغّله بعد admin_tools.sql.
--  كل شيء هنا يحدث داخل معاملة تُلغى في النهاية (raise exception)،
--  فلا تبقى أي بيانات اختبار في قاعدة البيانات. النتائج تظهر في رسالة الخطأ.
-- ============================================================
do $$
declare
  ua      uuid := gen_random_uuid();   -- مدير الاختبار
  us      uuid := gen_random_uuid();   -- موظف بلا صلاحية
  adm_id  uuid;
  stf_id  uuid;
  emp_id  uuid;
  wd      date := date '2026-12-07';   -- اثنين
  sat     date := date '2026-12-05';   -- سبت
  r       record;
  n       int;
  n2      int;
  nj      jsonb;
  msg     text;
  rep     text := '';
  lr_id   uuid;
begin
  insert into auth.users (id, email, aud, role, created_at, updated_at) values
    (ua, 'test-adm-a@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (us, 'test-adm-s@example.invalid', 'authenticated', 'authenticated', now(), now());

  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (ua, 'اختبار مدير', 'test-adm-a@example.invalid', true, true)
    returning id into adm_id;
  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (us, 'اختبار موظف', 'test-adm-s@example.invalid', false, true)
    returning id into stf_id;
  insert into public.employees (full_name, email, is_admin, is_active, work_days)
    values ('اختبار مناوب', 'test-adm-e@example.invalid', false, true, array[1,2,3,4,5])
    returning id into emp_id;

  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);

  -- T1: تصحيح يوم: حضور متأخر وانصراف مبكر، والسبب والمدير محفوظان، والمسافات تُمسح
  perform public.admin_set_attendance(emp_id, wd, timestamptz '2026-12-07 08:20:00+03', timestamptz '2026-12-07 19:00:00+03', 'تصحيح اختبار');
  select * into r from public.attendance where employee_id = emp_id and work_date = wd;
  rep := rep || 'T1 statuses=' || (r.check_in_status = 'late' and r.check_out_status = 'early')::text
              || ' reason=' || (r.correction_reason = 'تصحيح اختبار')::text
              || ' by_admin=' || (r.corrected_by = adm_id)::text
              || ' distances_null=' || (r.check_in_distance_m is null and r.check_out_distance_m is null)::text || E'\n';

  -- T2: تعديل ثانٍ لليوم نفسه يحدّث السجل ولا يكرره، ويُسجَّل تحديثاً
  perform public.admin_set_attendance(emp_id, wd, timestamptz '2026-12-07 08:00:00+03', timestamptz '2026-12-07 20:30:00+03', 'تصحيح ثانٍ');
  select count(*) into n from public.attendance where employee_id = emp_id and work_date = wd;
  select * into r from public.attendance where employee_id = emp_id and work_date = wd;
  rep := rep || 'T2 one_row=' || (n = 1)::text
              || ' on_time=' || (r.check_in_status = 'on_time' and r.check_out_status = 'on_time')::text || E'\n';

  -- T3: يوم عطلة للموظف (السبت ليس من أيام عمله) يُسجَّل off_day
  perform public.admin_set_attendance(emp_id, sat, timestamptz '2026-12-05 09:00:00+03', timestamptz '2026-12-05 10:00:00+03', 'يوم عمل إضافي');
  select * into r from public.attendance where employee_id = emp_id and work_date = sat;
  rep := rep || 'T3 off_day=' || (r.check_in_status = 'off_day' and r.check_out_status = 'off_day')::text || E'\n';

  -- T4 .. T8: رفض المدخلات غير الصالحة
  begin
    perform public.admin_set_attendance(emp_id, wd, timestamptz '2026-12-07 08:00:00+03', null, 'ab');
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'T4 short_reason=' || (msg like '%3 أحرف%')::text || E'\n';

  begin
    perform public.admin_set_attendance(emp_id, date '2026-12-20', timestamptz '2026-12-20 08:00:00+03', null, 'سبب مستقبلي');
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'T5 future_date=' || (msg like '%تاريخ مستقبلي%')::text || E'\n';

  begin
    perform public.admin_set_attendance(emp_id, wd, timestamptz '2026-12-07 10:00:00+03', timestamptz '2026-12-07 09:00:00+03', 'ترتيب خاطئ');
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'T6 checkout_order=' || (msg like '%بعد وقت الحضور%')::text || E'\n';

  begin
    perform public.admin_set_attendance(emp_id, wd, null, timestamptz '2026-12-07 19:00:00+03', 'انصراف بلا حضور');
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'T7 checkin_required=' || (msg like '%أدخل وقت الحضور%')::text || E'\n';

  begin
    perform public.admin_set_attendance(emp_id, wd, timestamptz '2026-12-06 23:00:00+03', null, 'تاريخ خاطئ');
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'T8 checkin_date=' || (msg like '%تاريخ السجل%')::text || E'\n';

  -- T9: الموظف العادي لا يستطيع التصحيح، ثم نعيد صلاحية المدير
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  begin
    perform public.admin_set_attendance(emp_id, wd, timestamptz '2026-12-07 08:00:00+03', null, 'محاولة موظف');
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'T9 staff_blocked=' || (msg like '%ليس لديك صلاحية%')::text || E'\n';
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);

  -- T10: حذف سجل اليوم يُسجَّل في سجل التغييرات مع سببه
  perform public.admin_set_attendance(emp_id, wd, null, null, 'حذف اختبار');
  select count(*) into n from public.attendance where employee_id = emp_id and work_date = wd;
  select count(*) into n2 from public.audit_log
   where table_name = 'attendance' and action = 'delete' and reason = 'حذف اختبار'
     and row_key = emp_id::text || '|' || wd::text;
  rep := rep || 'T10 deleted=' || (n = 0)::text || ' audit_delete=' || (n2 = 1)::text || E'\n';

  -- T11: السجل يحوي الإضافة والتعديل بالأسباب الصحيحة
  select count(*) into n from public.audit_log
   where table_name = 'attendance' and action = 'insert' and reason = 'تصحيح اختبار'
     and row_key = emp_id::text || '|' || wd::text;
  select count(*) into n2 from public.audit_log
   where table_name = 'attendance' and action = 'update' and reason = 'تصحيح ثانٍ'
     and row_key = emp_id::text || '|' || wd::text;
  rep := rep || 'T11 audit_insert=' || (n = 1)::text || ' audit_update=' || (n2 = 1)::text || E'\n';

  -- T12: تعديل اسم الموظف لا يكشف الاسم أو البريد أو معرّف الحساب في السجل
  update public.employees set full_name = 'اختبار تغيير', is_active = false where id = stf_id;
  select new_row into nj from public.audit_log
   where table_name = 'employees' and row_key = stf_id::text
   order by id desc limit 1;
  rep := rep || 'T12 names_masked=' || ((nj->>'full_name') is null and (nj->>'email') is null
                                        and (nj->>'user_id') is null and (nj->>'is_admin') is not null)::text || E'\n';

  -- T13: الموظف العادي لا يقرأ سجل التغييرات، والمدير يقرؤه
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  select count(*) into n from public.audit_log;
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);
  select count(*) into n2 from public.audit_log;
  reset role;
  rep := rep || 'T13 staff_sees_none=' || (n = 0)::text || ' admin_sees_some=' || (n2 > 0)::text || E'\n';

  -- T14: الدالة غير متاحة للزوار (anon)
  rep := rep || 'T14 anon_blocked=' || (not has_function_privilege('anon', 'public.admin_set_attendance(uuid, date, timestamptz, timestamptz, text)', 'EXECUTE'))::text || E'\n';

  -- T15: نص سبب الإجازة لا يدخل سجل التغييرات، ومسحه وحده (كما يفعل حذف الحساب) لا يُسجَّل
  insert into public.leave_requests (employee_id, start_date, end_date, reason, status)
    values (emp_id, date '2026-12-10', date '2026-12-11', 'سبب خاص للاختبار', 'pending')
    returning id into lr_id;
  update public.leave_requests set status = 'approved', decided_at = now() where id = lr_id;
  update public.leave_requests set reason = '' where id = lr_id;
  select count(*) into n from public.audit_log
   where table_name = 'leave_requests' and (old_row ->> 'reason' is not null or new_row ->> 'reason' is not null);
  select count(*) into n2 from public.audit_log
   where table_name = 'leave_requests' and row_key = lr_id::text;
  rep := rep || 'T15 leave_reason_absent=' || (n = 0)::text || ' leave_changes_logged=' || (n2 = 2)::text || E'\n';

  raise exception 'ADMIN_TOOLS_TESTS (لم يُحفظ شيء): %', E'\n' || rep;
end $$;
