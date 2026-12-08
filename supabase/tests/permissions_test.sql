-- ============================================================
--  اختبار الصلاحيات (المشرفون). شغّله بعد permissions.sql.
--  كل شيء هنا يحدث داخل معاملة تُلغى في النهاية (raise exception)،
--  فلا تبقى أي بيانات اختبار في قاعدة البيانات. النتائج تظهر في رسالة الخطأ.
-- ============================================================
do $$
declare
  ua     uuid := gen_random_uuid();   -- المدير
  uv     uuid := gen_random_uuid();   -- مشرف: عرض الحضور فقط
  uf     uuid := gen_random_uuid();   -- مشرف: تصحيح الحضور
  ud     uuid := gen_random_uuid();   -- مشرف: قرار الإجازات
  uq     uuid := gen_random_uuid();   -- مشرف: رمز QR فقط
  us     uuid := gen_random_uuid();   -- موظف بلا صلاحيات
  adm    uuid;
  vw     uuid;
  fx     uuid;
  dc     uuid;
  qe     uuid;
  st     uuid;
  tg     uuid;                        -- موظف مستهدف بلا حساب دخول
  d      date := (now() at time zone 'Asia/Riyadh')::date - 2;
  lr     uuid;                        -- طلب الموظف المستهدف
  lr_v   uuid;                        -- طلب آخر لا يبت فيه إلا المدير
  lr_own uuid;                        -- طلب المشرف نفسه
  total_emp int;
  total_att int;
  total_lv  int;
  n      int;
  n2     int;
  n3     int;
  ok     boolean;
  msg    text;
  s      text;
  rep    text := '';
begin
  insert into auth.users (id, email, aud, role, created_at, updated_at) values
    (ua, 'perm-adm@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (uv, 'perm-view@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (uf, 'perm-fix@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (ud, 'perm-dec@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (uq, 'perm-qr@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (us, 'perm-stf@example.invalid', 'authenticated', 'authenticated', now(), now());

  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (ua, 'اختبار مدير', 'perm-adm@example.invalid', true, true) returning id into adm;
  insert into public.employees (user_id, full_name, email, is_admin, is_active, permissions)
    values (uv, 'اختبار عرض', 'perm-view@example.invalid', false, true, array['attendance_view']) returning id into vw;
  insert into public.employees (user_id, full_name, email, is_admin, is_active, permissions)
    values (uf, 'اختبار تصحيح', 'perm-fix@example.invalid', false, true, array['attendance_fix']) returning id into fx;
  insert into public.employees (user_id, full_name, email, is_admin, is_active, permissions)
    values (ud, 'اختبار قرار', 'perm-dec@example.invalid', false, true, array['leave_decide']) returning id into dc;
  insert into public.employees (user_id, full_name, email, is_admin, is_active, permissions)
    values (uq, 'اختبار رمز', 'perm-qr@example.invalid', false, true, array['qr']) returning id into qe;
  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (us, 'اختبار موظف', 'perm-stf@example.invalid', false, true) returning id into st;
  insert into public.employees (full_name, email, is_admin, is_active)
    values ('اختبار مستهدف', 'perm-tg@example.invalid', false, true) returning id into tg;

  insert into public.attendance (employee_id, work_date, check_in_at, check_in_status) values
    (tg, d, (d::text || ' 08:00:00+03')::timestamptz, 'on_time'),
    (st, d, (d::text || ' 08:10:00+03')::timestamptz, 'late');
  insert into public.employee_pay (employee_id, monthly_salary) values (tg, 3000);
  insert into public.leave_requests (employee_id, start_date, end_date, reason, status)
    values (tg, d + 10, d + 11, 'إجازة اختبار', 'pending') returning id into lr;
  insert into public.leave_requests (employee_id, start_date, end_date, reason, status)
    values (tg, d + 20, d + 21, 'إجازة اختبار ثانية', 'pending') returning id into lr_v;
  insert into public.leave_requests (employee_id, start_date, end_date, reason, status)
    values (dc, d + 30, d + 31, 'إجازة المشرف نفسه', 'pending') returning id into lr_own;

  select count(*) into total_emp from public.employees;
  select count(*) into total_att from public.attendance;
  select count(*) into total_lv from public.leave_requests;

  -- P1: المشرف الذي يملك العرض يرى سجلات الجميع، والموظف يرى سجله فقط
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uv, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uv::text, true);
  select count(*) into n from public.attendance;
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  select count(*) into n2 from public.attendance;
  reset role;
  rep := rep || 'P1 viewer_sees_all=' || (n = total_att)::text
              || ' staff_sees_own=' || (n2 = 1)::text || E'\n';

  -- P2: التصحيح للمشرف الذي يملك صلاحيته فقط، وغيره يُرفض بالرسالة نفسها
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uf, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uf::text, true);
  perform public.admin_set_attendance(tg, d, (d::text || ' 08:30:00+03')::timestamptz, null, 'تصحيح من المشرف');
  reset role;
  select (a.corrected_by = fx) into ok from public.attendance a where a.employee_id = tg and a.work_date = d;
  rep := rep || 'P2 fixer_corrects=' || coalesce(ok, false)::text;

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uv, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uv::text, true);
  begin
    perform public.admin_set_attendance(tg, d, (d::text || ' 08:40:00+03')::timestamptz, null, 'محاولة من العرض');
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  reset role;
  rep := rep || ' viewer_blocked=' || (msg like '%ليس لديك صلاحية%')::text;

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  begin
    perform public.admin_set_attendance(tg, d, (d::text || ' 08:40:00+03')::timestamptz, null, 'محاولة موظف');
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  reset role;
  rep := rep || ' staff_blocked=' || (msg like '%ليس لديك صلاحية%')::text || E'\n';

  -- P3: المشرف لا يصحح حضوره بنفسه
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uf, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uf::text, true);
  begin
    perform public.admin_set_attendance(fx, d, (d::text || ' 08:30:00+03')::timestamptz, null, 'تصحيح ذاتي');
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  reset role;
  rep := rep || 'P3 self_fix_blocked=' || (msg like '%بنفسك%')::text || E'\n';

  -- P4: صلاحية التصحيح تتضمن العرض
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uf, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uf::text, true);
  select count(*) into n from public.attendance;
  reset role;
  rep := rep || 'P4 fixer_reads_all=' || (n = total_att)::text || E'\n';

  -- P5: المشرف الذي يملك القرار يقبل طلب موظف آخر، ولا يبت في طلبه، ولا يحذف الطلبات
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', ud, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ud::text, true);
  update public.leave_requests set status = 'approved', decided_at = now() where id = lr;
  begin
    update public.leave_requests set status = 'approved', decided_at = now() where id = lr_own;
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  delete from public.leave_requests where id = lr_v;
  get diagnostics n = row_count;
  reset role;
  select (status = 'approved') into ok from public.leave_requests where id = lr;
  rep := rep || 'P5 decider_approves=' || coalesce(ok, false)::text
              || ' self_decision_blocked=' || (msg like '%بنفسك%')::text
              || ' cannot_delete=' || (n = 0)::text || E'\n';

  -- P6: من لا يملك صلاحية القرار لا يغيّر الطلب، ولا يظهر له خطأ (الطلب غير مرئي للتحديث)
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uv, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uv::text, true);
  update public.leave_requests set status = 'approved', decided_at = now() where id = lr_v;
  get diagnostics n = row_count;
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  update public.leave_requests set status = 'approved', decided_at = now() where id = lr_v;
  get diagnostics n2 = row_count;
  reset role;
  select (status = 'pending') into ok from public.leave_requests where id = lr_v;
  rep := rep || 'P6 others_cannot_decide=' || (n = 0 and n2 = 0 and coalesce(ok, false))::text || E'\n';

  -- P7: المشرف يغيّر حالة الطلب فقط، فلا يعدّل تاريخ الإجازة
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', ud, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ud::text, true);
  begin
    update public.leave_requests set start_date = start_date + 1 where id = lr_v;
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  reset role;
  rep := rep || 'P7 status_only=' || (msg like '%تغيير حالة الطلب فقط%')::text || E'\n';

  -- P8: من يملك القرار يرى الطلبات كلها، ومن لا يملكه لا يرى أي طلب
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', ud, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ud::text, true);
  select count(*) into n from public.leave_requests;
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uv, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uv::text, true);
  select count(*) into n2 from public.leave_requests;
  reset role;
  rep := rep || 'P8 decider_sees_all=' || (n = total_lv)::text
              || ' viewer_sees_none=' || (n2 = 0)::text || E'\n';

  -- P9: من لا يملك صلاحية إدارة الموظفين لا يرى إلا سطره
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uv, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uv::text, true);
  select count(*) into n from public.employees;
  reset role;
  rep := rep || 'P9 viewer_sees_own_row_only=' || (n = 1)::text || E'\n';

  -- P10: المشرفون لا يمنحون الصلاحيات ولا يغيّرونها، ولا يمنحون أنفسهم
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uf, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uf::text, true);
  update public.employees set permissions = array['leave_decide', 'qr'] where id = fx;
  get diagnostics n = row_count;
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  update public.employees set permissions = array['qr'] where id = st;
  get diagnostics n2 = row_count;
  reset role;
  select ((select permissions from public.employees where id = fx) = array['attendance_fix']::text[]
          and (select permissions from public.employees where id = st) = '{}'::text[]) into ok;
  rep := rep || 'P10 supervisors_cannot_grant=' || (n = 0 and n2 = 0 and coalesce(ok, false))::text || E'\n';

  -- P11: المدير يمنح الصلاحيات ويسحبها
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);
  update public.employees set permissions = array['leave_decide', 'qr'] where id = dc;
  get diagnostics n = row_count;
  reset role;
  select (permissions = array['leave_decide', 'qr']::text[]) into ok from public.employees where id = dc;
  rep := rep || 'P11 manager_grants=' || (n = 1 and coalesce(ok, false))::text || E'\n';

  -- P12: الصلاحية خارج القائمة المعتمدة مرفوضة
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);
  begin
    update public.employees set permissions = array['payroll'] where id = dc;
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  reset role;
  rep := rep || 'P12 invalid_permission_blocked=' || (msg like '%employees_permissions_valid%')::text || E'\n';

  -- P13: المدير لا يحمل صلاحيات منفصلة، فتُفرَّغ قائمته عند تعيينه
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);
  update public.employees set is_admin = true, permissions = array['qr'] where id = st;
  reset role;
  select (is_admin and permissions = '{}'::text[]) into ok from public.employees where id = st;
  rep := rep || 'P13 manager_has_no_permissions=' || coalesce(ok, false)::text || E'\n';

  -- P14: يمكن تخفيض مدير آخر، ولا يُخفَّض آخر مدير نشط
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);
  update public.employees set is_admin = false where id = st;
  get diagnostics n = row_count;
  begin
    update public.employees set is_admin = false where id = adm;
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  reset role;
  rep := rep || 'P14 demote_other_allowed=' || (n = 1)::text
              || ' last_manager_kept=' || (msg like '%آخر مدير نشط%')::text || E'\n';

  -- P15: أسماء الموظفين تظهر لمن له صلاحية تحتاجها فقط، وبالأعمدة الثلاثة فقط
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uv, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uv::text, true);
  select count(*) into n from public.staff_public;
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  select count(*) into n2 from public.staff_public;
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uq, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uq::text, true);
  select count(*) into n3 from public.staff_public;
  reset role;
  select string_agg(column_name, ',' order by ordinal_position) into s
    from information_schema.columns
   where table_schema = 'public' and table_name = 'staff_public';
  rep := rep || 'P15 viewer_sees_names=' || (n = total_emp)::text
              || ' staff_sees_none=' || (n2 = 0)::text
              || ' qr_sees_none=' || (n3 = 0)::text
              || ' columns=' || (s = 'id,full_name,is_active')::text
              || ' anon_blocked=' || (not has_table_privilege('anon', 'public.staff_public', 'SELECT'))::text || E'\n';

  -- P16: رمز QR للمشرف الذي يملك صلاحيته فقط
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uq, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uq::text, true);
  s := public.admin_current_qr();
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uv, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uv::text, true);
  begin
    perform public.admin_current_qr();
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  reset role;
  rep := rep || 'P16 qr_holder_gets_code=' || (s like 'ATT:%')::text
              || ' viewer_blocked=' || (msg like '%ليس لديك صلاحية%')::text || E'\n';

  -- P17: الرواتب وسجل التغييرات للمدير وحده
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uv, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uv::text, true);
  select count(*) into n from public.employee_pay;
  select count(*) into n2 from public.audit_log;
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', ud, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ud::text, true);
  select count(*) into n3 from public.audit_log;
  reset role;
  rep := rep || 'P17 no_salary_or_log=' || (n = 0 and n2 = 0 and n3 = 0)::text || E'\n';

  -- P18: الدوام الساري يقرؤه من يملك العرض فقط
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uv, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uv::text, true);
  select count(*) into n from public.employee_schedule_history where employee_id = tg;
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', uq, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uq::text, true);
  select count(*) into n2 from public.employee_schedule_history where employee_id = tg;
  reset role;
  rep := rep || 'P18 viewer_reads_schedule=' || (n >= 1)::text
              || ' qr_reads_none=' || (n2 = 0)::text || E'\n';

  -- P19: الدوال غير متاحة للزوار، ورمز QR متاح للمستخدم المسجل الذي يملك صلاحيته
  rep := rep || 'P19 anon_blocked=' || (
       not has_function_privilege('anon', 'public.has_permission(text)', 'EXECUTE')
   and not has_function_privilege('anon', 'public.admin_current_qr()', 'EXECUTE')
   and not has_function_privilege('anon', 'public.admin_set_attendance(uuid, date, timestamptz, timestamptz, text)', 'EXECUTE')
   and has_function_privilege('authenticated', 'public.admin_current_qr()', 'EXECUTE')
  )::text || E'\n';

  raise exception 'PERMISSIONS_TESTS (لم يُحفظ شيء): %', E'\n' || rep;
end $$;
