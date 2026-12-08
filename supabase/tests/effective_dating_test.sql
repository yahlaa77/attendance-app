-- ============================================================
--  اختبار تواريخ السريان للرواتب والدوام. شغّله بعد effective_dating.sql.
--  كل شيء هنا يحدث داخل معاملة تُلغى في النهاية (raise exception)،
--  فلا تبقى أي بيانات اختبار في قاعدة البيانات. النتائج تظهر في رسالة الخطأ.
-- ============================================================
do $$
declare
  ua       uuid := gen_random_uuid();   -- مدير الاختبار
  us       uuid := gen_random_uuid();   -- موظف بلا صلاحية
  adm_id   uuid;
  stf_id   uuid;
  emp_id   uuid;
  today    date := (now() at time zone 'Asia/Riyadh')::date;
  d1       date := today - 30;          -- بداية الجدول الأقدم
  d2       date := today - 20;          -- تغيير لاحق
  s        public.employee_schedule_history%rowtype;
  n        int;
  n2       int;
  before_n int;
  after_n  int;
  msg      text;
  mirror   time;
  rep      text := '';
  slot     bigint;
  qr       text;
  res      json;
  dow_t    int := extract(isodow from today)::int;
begin
  insert into auth.users (id, email, aud, role, created_at, updated_at) values
    (ua, 'eff-adm@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (us, 'eff-stf@example.invalid', 'authenticated', 'authenticated', now(), now());

  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (ua, 'اختبار مدير', 'eff-adm@example.invalid', true, true)
    returning id into adm_id;
  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (us, 'اختبار موظف', 'eff-stf@example.invalid', false, true)
    returning id into stf_id;
  insert into public.employees (full_name, email, is_admin, is_active, work_start, work_end, grace_minutes, work_days)
    values ('اختبار دوام', 'eff-e@example.invalid', false, true, '08:00', '20:00', 5, array[1,2,3,4,5,6,7])
    returning id into emp_id;

  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);

  -- E0: إضافة الموظف تكتب أول سطر دوام بتاريخ اليوم
  select count(*) into n from public.employee_schedule_history where employee_id = emp_id and valid_from = today;
  rep := rep || 'E0 initial_row=' || (n = 1)::text || E'\n';

  -- E1: تغيير بتاريخ سابق لا يغيّر الأعمدة الحالية إذا لم يكن أحدث سطر، ويبقى الأقدم على حاله
  perform public.admin_set_schedule(emp_id, d1, '07:00', '19:00', 5, array[1,2,3,4,5,6,7]);
  perform public.admin_set_schedule(emp_id, d2, '09:00', '21:00', 10, array[1,2,3,4,5,6,7]);
  select work_start into mirror from public.employees where id = emp_id;
  rep := rep || 'E1 mirror_unchanged=' || (mirror = time '08:00')::text || E'\n';

  -- E2: الحضور يُحسب بالدوام الساري في ذلك اليوم: 08:30 متأخر قبل d2 (07:00 + سماح 5)، وفي الوقت بعد d2 (09:00 + سماح 10)
  perform public.admin_set_attendance(emp_id, d1 + 1, ((d1 + 1)::text || ' 08:30:00+03')::timestamptz, null, 'اختبار دوام قديم');
  perform public.admin_set_attendance(emp_id, d2 + 1, ((d2 + 1)::text || ' 08:30:00+03')::timestamptz, null, 'اختبار دوام جديد');
  select check_in_status into msg from public.attendance where employee_id = emp_id and work_date = d1 + 1;
  rep := rep || 'E2 old_schedule_late=' || (msg = 'late')::text;
  select check_in_status into msg from public.attendance where employee_id = emp_id and work_date = d2 + 1;
  rep := rep || ' new_schedule_on_time=' || (msg = 'on_time')::text || E'\n';

  -- E3: لا تُقبل تواريخ مستقبلية، ولا يكتب الموظف العادي الدوام أو الراتب
  begin
    perform public.admin_set_schedule(emp_id, today + 1, '08:00', '20:00', 5, array[1,2,3,4,5,6,7]);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'E3 future_schedule_blocked=' || (msg like '%بعد اليوم%')::text;
  begin
    perform public.admin_set_salary(emp_id, today + 1, 3000);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || ' future_salary_blocked=' || (msg like '%بعد اليوم%')::text || E'\n';

  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  begin
    perform public.admin_set_salary(emp_id, d1, 3000);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'E3 staff_salary_blocked=' || (msg like '%للمدير فقط%')::text || E'\n';
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);

  -- E4: الراتب بتاريخ سريان: القديم قبل d2، والجديد بعده، والعمود الحالي يساوي أحدث سطر
  perform public.admin_set_salary(emp_id, d1, 3000);
  perform public.admin_set_salary(emp_id, d2, 3300);
  select monthly_salary into n from public.employee_pay where employee_id = emp_id;
  rep := rep || 'E4 salary_before=' || (public.salary_on(emp_id, d1 + 5) = 3000)::text
              || ' salary_after=' || (public.salary_on(emp_id, d2 + 5) = 3300)::text
              || ' mirror_is_latest=' || (n = 3300)::text || E'\n';

  -- E5: التعديل من النسخة القديمة (كتابة مباشرة على employee_pay والأعمدة) يُسجَّل بتاريخ اليوم
  insert into public.employee_pay (employee_id, monthly_salary) values (emp_id, 3600)
    on conflict (employee_id) do update set monthly_salary = excluded.monthly_salary;
  update public.employees set work_end = '19:30' where id = emp_id;
  select count(*) into n from public.employee_pay_history
   where employee_id = emp_id and valid_from = today and monthly_salary = 3600;
  select count(*) into n2 from public.employee_schedule_history
   where employee_id = emp_id and valid_from = today and work_end = time '19:30';
  rep := rep || 'E5 legacy_salary_logged=' || (n = 1)::text
              || ' legacy_schedule_logged=' || (n2 = 1)::text || E'\n';

  -- E6: تغيير الدوام من التطبيق الجديد يُسجَّل في سجل التغييرات، ولا يُكرَّر في سجل الموظف
  select count(*) into before_n from public.audit_log where table_name = 'employees' and row_key = emp_id::text;
  perform public.admin_set_schedule(emp_id, today, '10:00', '22:00', 5, array[1,2,3,4,5,6,7]);
  select count(*) into after_n from public.audit_log where table_name = 'employees' and row_key = emp_id::text;
  select count(*) into n from public.audit_log
   where table_name = 'employee_schedule_history' and action = 'update'
     and row_key = emp_id::text || '|' || today::text;
  rep := rep || 'E6 no_duplicate_employee_log=' || (before_n = after_n)::text
              || ' history_logged=' || (n >= 1)::text || E'\n';

  -- E7: الموظف العادي لا يقرأ الرواتب ولا سجل الدوام
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  select count(*) into n from public.employee_pay_history;
  select count(*) into n2 from public.employee_schedule_history;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);
  rep := rep || 'E7 staff_reads_none=' || (n = 0 and n2 = 0)::text || E'\n';

  -- E8: قبل أول سطر تُستخدم قيمة أول سطر
  s := public.schedule_on(emp_id, d1 - 5);
  rep := rep || 'E8 before_first_row_uses_first=' || (s.valid_from = d1)::text
              || ' salary_before_first=' || (public.salary_on(emp_id, d1 - 5) = 3000)::text || E'\n';

  -- R1: تسجيل الحضور بالـQR يستخدم الدوام الساري اليوم: بداية 00:00 وسماح 0 فالحضور الآن متأخر
  perform public.admin_set_schedule(stf_id, today, '00:00', '23:59', 0, array[1,2,3,4,5,6,7]);
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  slot := floor(extract(epoch from now()) / 30)::bigint;
  qr := 'ATT:' || slot || ':' || encode(hmac(slot::text, (select qr_key from public.secrets where id = 1), 'sha256'), 'hex');
  res := public.record_attendance(qr, 20.476423, 45.579114, null);
  rep := rep || 'R1 checkin_late_by_today_schedule=' || ((res->>'status') = 'late')::text || E'\n';

  -- R2: يوم ليس من أيام عمل الموظف يُسجَّل off_day (الإداري بجدول لا يشمل اليوم الحالي)
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);
  perform public.admin_set_schedule(adm_id, today, '08:00', '20:00', 5, array[case when dow_t = 1 then 2 else 1 end]);
  slot := floor(extract(epoch from now()) / 30)::bigint;
  qr := 'ATT:' || slot || ':' || encode(hmac(slot::text, (select qr_key from public.secrets where id = 1), 'sha256'), 'hex');
  res := public.record_attendance(qr, 20.476423, 45.579114, null);
  rep := rep || 'R2 checkin_off_day=' || ((res->>'status') = 'off_day')::text || E'\n';

  raise exception 'EFFECTIVE_DATING_TESTS (لم يُحفظ شيء): %', E'\n' || rep;
end $$;
