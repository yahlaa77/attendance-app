-- ============================================================
--  اختبار المهام اليومية. شغّله بعد tasks.sql.
--  كل شيء هنا يحدث داخل معاملة تُلغى في النهاية (raise exception)، فلا تبقى بيانات اختبار.
--  النتائج تظهر في رسالة الخطأ.
-- ============================================================
do $$
declare
  u_adm uuid := gen_random_uuid();   -- المدير
  u_sup uuid := gen_random_uuid();   -- مشرف بصلاحية tasks
  u_st  uuid := gen_random_uuid();   -- موظف عادي
  u_oth uuid := gen_random_uuid();   -- زميل عادي
  u_qr  uuid := gen_random_uuid();   -- مشرف برمز QR فقط
  e_adm uuid := gen_random_uuid();
  e_sup uuid := gen_random_uuid();
  e_st  uuid := gen_random_uuid();
  e_oth uuid := gen_random_uuid();
  e_qr  uuid := gen_random_uuid();
  e_off uuid := gen_random_uuid();   -- موظف معطّل
  d     date := (now() at time zone 'Asia/Riyadh')::date;
  t_own uuid;   -- مهمة للموظف اليوم
  t_oth uuid;   -- مهمة لزميله اليوم
  t_tom uuid;   -- مهمة للموظف غداً
  x     uuid;
  msg   text;
  n     int;
  n2    int;
  total int;
  ok    boolean;
  ok2   boolean;
  ok3   boolean;
  rep   text := '';
begin
  insert into auth.users (id, email, aud, role, email_confirmed_at, created_at, updated_at) values
    (u_adm, 'adm-task@example.invalid', 'authenticated', 'authenticated', now(), now(), now()),
    (u_sup, 'sup-task@example.invalid', 'authenticated', 'authenticated', now(), now(), now()),
    (u_st,  'st-task@example.invalid',  'authenticated', 'authenticated', now(), now(), now()),
    (u_oth, 'oth-task@example.invalid', 'authenticated', 'authenticated', now(), now(), now()),
    (u_qr,  'qr-task@example.invalid',  'authenticated', 'authenticated', now(), now(), now());

  insert into public.employees (id, user_id, full_name, email, is_admin, is_active, permissions, work_start, work_end, grace_minutes, work_days) values
    (e_adm, u_adm, 'مدير المهام', 'adm-task@example.invalid', true,  true,  '{}',          '08:00', '20:00', 5, array[1,2,3,4,5,6,7]),
    (e_sup, u_sup, 'مشرف المهام', 'sup-task@example.invalid', false, true,  array['tasks'], '08:00', '20:00', 5, array[1,2,3,4,5,6,7]),
    (e_st,  u_st,  'موظف المهام', 'st-task@example.invalid',  false, true,  '{}',          '08:00', '20:00', 5, array[1,2,3,4,5,6,7]),
    (e_oth, u_oth, 'زميل المهام', 'oth-task@example.invalid', false, true,  '{}',          '08:00', '20:00', 5, array[1,2,3,4,5,6,7]),
    (e_qr,  u_qr,  'مشرف QR',     'qr-task@example.invalid',  false, true,  array['qr'],   '08:00', '20:00', 5, array[1,2,3,4,5,6,7]),
    (e_off, null,  'موظف متوقف',  'off-task@example.invalid', false, false, '{}',          '08:00', '20:00', 5, array[1,2,3,4,5,6,7]);

  -- T1: المدير يوزّع مهمة لموظف لليوم، ويُحفظ الاسم والتفاصيل بعد تنظيفهما من المسافات
  perform set_config('request.jwt.claims', json_build_object('sub', u_adm, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_adm::text, true);
  t_own := public.admin_add_task(e_st, d, '  جرد الحليب  ', 'عدد العلب');
  select exists (select 1 from public.daily_tasks where id = t_own and title = 'جرد الحليب'
                  and details = 'عدد العلب' and employee_id = e_st and work_date = d) into ok;
  rep := rep || 'T1 admin_assigns_today=' || coalesce(ok, false)::text || E'\n';

  -- T2: مشرف بصلاحية tasks يوزّع لزميل لليوم، ولموظف لغد
  perform set_config('request.jwt.claims', json_build_object('sub', u_sup, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_sup::text, true);
  t_oth := public.admin_add_task(e_oth, d, 'تنظيف الطاولات', null);
  t_tom := public.admin_add_task(e_st, d + 1, 'مهمة الغد', null);
  rep := rep || 'T2 supervisor_assigns=' || (t_oth is not null and t_tom is not null)::text || E'\n';

  -- T3: موظف عادي، ومشرف QR فقط، لا يوزّعان المهام
  perform set_config('request.jwt.claims', json_build_object('sub', u_st, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_st::text, true);
  begin
    x := public.admin_add_task(e_oth, d, 'محاولة موظف', null);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  ok := msg like '%ليس لديك صلاحية%';
  perform set_config('request.jwt.claims', json_build_object('sub', u_qr, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_qr::text, true);
  begin
    x := public.admin_add_task(e_oth, d, 'محاولة QR', null);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  ok2 := msg like '%ليس لديك صلاحية%';
  rep := rep || 'T3 staff_and_qr_refused=' || (coalesce(ok, false) and coalesce(ok2, false))::text || E'\n';

  -- T4: التاريخ الماضي، وما بعد 60 يوماً، والعنوان الفارغ، والتفاصيل الطويلة، والموظف المعطّل تُرفض
  perform set_config('request.jwt.claims', json_build_object('sub', u_adm, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_adm::text, true);
  begin
    x := public.admin_add_task(e_st, d - 1, 'مهمة ماضية', null);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  ok := msg like '%تاريخ المهمة%';
  begin
    x := public.admin_add_task(e_st, d + 61, 'مهمة بعيدة', null);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  ok2 := msg like '%تاريخ المهمة%';
  rep := rep || 'T4 past_refused=' || coalesce(ok, false)::text || ' far_refused=' || coalesce(ok2, false)::text;
  begin
    x := public.admin_add_task(e_st, d, '   ', null);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  ok := msg like '%عنوان المهمة%';
  begin
    x := public.admin_add_task(e_st, d, 'مهمة طويلة', repeat('س', 1001));
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  ok2 := msg like '%تفاصيل المهمة%';
  rep := rep || ' blank_refused=' || coalesce(ok, false)::text || ' long_refused=' || coalesce(ok2, false)::text;
  begin
    x := public.admin_add_task(e_off, d, 'لموظف متوقف', null);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  ok := msg like '%الموظف غير موجود%';
  rep := rep || ' inactive_refused=' || coalesce(ok, false)::text || E'\n';

  -- T5: الموظف يرى مهامه فقط (اليوم وغداً)، والمشرف بصلاحية tasks يرى الكل
  select count(*) into total from public.daily_tasks;
  perform set_config('request.jwt.claims', json_build_object('sub', u_st, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_st::text, true);
  set local role authenticated;
  select count(*) into n from public.daily_tasks;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', u_sup, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_sup::text, true);
  set local role authenticated;
  select count(*) into n2 from public.daily_tasks;
  reset role;
  rep := rep || 'T5 staff_sees_own=' || (n = 2)::text || ' supervisor_sees_all=' || (n2 = total)::text || E'\n';

  -- T6: لا كتابة مباشرة على الجدول، وغير المسجّل لا يقرأ شيئاً، والموظف لا يحذف مهمة بنفسه
  rep := rep || 'T6 no_direct_write=' || (not has_table_privilege('authenticated', 'public.daily_tasks', 'INSERT')
             and not has_table_privilege('authenticated', 'public.daily_tasks', 'UPDATE')
             and not has_table_privilege('authenticated', 'public.daily_tasks', 'DELETE')
             and has_table_privilege('authenticated', 'public.daily_tasks', 'SELECT')
             and not has_table_privilege('anon', 'public.daily_tasks', 'SELECT'))::text;
  perform set_config('request.jwt.claims', json_build_object('sub', u_st, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_st::text, true);
  set local role authenticated;
  begin
    delete from public.daily_tasks where id = t_own;
    msg := 'deleted';
  exception when others then
    msg := sqlerrm;
  end;
  reset role;
  rep := rep || ' direct_delete_denied=' || (msg like '%permission denied%')::text || E'\n';

  -- T7: الموظف يُنجز مهمته اليوم، ولا يلمس مهمة زميله، ولا مهمة الغد
  perform set_config('request.jwt.claims', json_build_object('sub', u_st, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_st::text, true);
  set local role authenticated;
  perform public.task_set_done(t_own, true);
  select exists (select 1 from public.daily_tasks where id = t_own and done_at is not null) into ok;
  begin
    perform public.task_set_done(t_oth, true);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  ok2 := msg like '%المهمة غير موجودة%';
  begin
    perform public.task_set_done(t_tom, true);
    msg := 'accepted';
  exception when others then
    msg := sqlerrm;
  end;
  ok3 := msg like '%لا يمكن تعديل إلا مهام اليوم%';
  reset role;
  rep := rep || 'T7 staff_marks_own=' || coalesce(ok, false)::text
             || ' not_others=' || coalesce(ok2, false)::text
             || ' today_only=' || coalesce(ok3, false)::text || E'\n';

  -- T8: المدير يصحّح الإنجاز، ولا يحذف المهمة المنجزة، ويحذف المهمة غير المنجزة
  perform set_config('request.jwt.claims', json_build_object('sub', u_adm, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_adm::text, true);
  perform public.admin_set_task_done(t_oth, true);
  begin
    perform public.admin_delete_task(t_oth);
    msg := 'deleted';
  exception when others then
    msg := sqlerrm;
  end;
  ok := msg like '%لا يمكن حذف هذه المهمة%' and exists (select 1 from public.daily_tasks where id = t_oth);
  perform public.admin_set_task_done(t_oth, false);
  ok2 := exists (select 1 from public.daily_tasks where id = t_oth and done_at is null);
  perform public.admin_delete_task(t_tom);
  ok3 := not exists (select 1 from public.daily_tasks where id = t_tom);
  rep := rep || 'T8 admin_corrects_and_deletes=' || (coalesce(ok, false) and coalesce(ok2, false) and coalesce(ok3, false))::text || E'\n';

  -- T9: كل توزيع وإنجاز وحذف يُسجَّل في سجل التغييرات
  rep := rep || 'T9 changes_audited=' || (exists (select 1 from public.audit_log where table_name = 'daily_tasks' and action = 'insert')
             and exists (select 1 from public.audit_log where table_name = 'daily_tasks' and action = 'update'))::text || E'\n';

  -- T10: الدوال تُنفَّذ للمسجّلين فقط
  rep := rep || 'T10 grants=' || (has_function_privilege('authenticated', 'public.admin_add_task(uuid, date, text, text)', 'EXECUTE')
             and has_function_privilege('authenticated', 'public.admin_delete_task(uuid)', 'EXECUTE')
             and has_function_privilege('authenticated', 'public.admin_set_task_done(uuid, boolean)', 'EXECUTE')
             and has_function_privilege('authenticated', 'public.task_set_done(uuid, boolean)', 'EXECUTE')
             and not has_function_privilege('anon', 'public.admin_add_task(uuid, date, text, text)', 'EXECUTE')
             and not has_function_privilege('anon', 'public.task_set_done(uuid, boolean)', 'EXECUTE'))::text || E'\n';

  -- T11: صلاحية tasks مقبولة، والمفتاح غير المعروف مرفوض، وأسماء الموظفين تظهر لمن يوزّع المهام فقط
  begin
    update public.employees set permissions = array['bogus'] where id = e_st;
    msg := 'accepted';
  exception when check_violation then
    msg := 'rejected';
  end;
  perform set_config('request.jwt.claims', json_build_object('sub', u_sup, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_sup::text, true);
  set local role authenticated;
  select count(*) into n from public.staff_public;
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', u_st, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', u_st::text, true);
  set local role authenticated;
  select count(*) into n2 from public.staff_public;
  reset role;
  rep := rep || 'T11 bogus_rejected=' || (msg = 'rejected')::text
             || ' supervisor_sees_names=' || (n = (select count(*) from public.employees))::text
             || ' staff_sees_no_names=' || (n2 = 0)::text || E'\n';

  raise exception 'TASKS_TESTS (لم يُحفظ شيء): %', E'\n' || rep;
end $$;
