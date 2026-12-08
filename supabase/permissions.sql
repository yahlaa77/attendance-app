-- ============================================================
--  صلاحيات الموظفين (المشرفون): المدير وحده يمنحها ويسحبها
--  شغّل هذا الملف بعد effective_dating.sql مرة واحدة من SQL Editor. آمن للتكرار.
--  بعده شغّل supabase/tests/permissions_test.sql (يُلغى كل شيء في نهايته).
--
--  موظف عادي يصبح مشرفاً عند منحه صلاحية أو أكثر من هذه:
--    attendance_view  عرض حضور الموظفين وسجلاتهم والدوام الساري (لتحديد الغياب والعطلات)
--    attendance_fix   تصحيح حضور الموظفين؛ تتضمن العرض، ولا يصحح المشرف حضوره بنفسه
--    leave_decide     قبول طلبات الإجازة أو رفضها؛ لا يبت في طلبه، ولا يحذف الطلبات
--    qr               عرض رمز QR لتسجيل الحضور على جهاز الفرع
--  لا تُمنح أبداً: الرواتب والمكافآت والخصومات، وسجل التغييرات، والنسخ الاحتياطي،
--  وإعدادات الفرع، وإضافة الموظفين وتعديل بياناتهم.
-- ============================================================

-- 1) الصلاحيات الممنوحة لكل موظف
alter table public.employees add column if not exists permissions text[] not null default '{}';

alter table public.employees drop constraint if exists employees_permissions_valid;
alter table public.employees add constraint employees_permissions_valid
  check (permissions <@ array['attendance_view','attendance_fix','leave_decide','qr']::text[]);

-- المدير لا يحتاج صلاحيات منفصلة: تُفرَّغ قائمته عند تعيينه
create or replace function public.normalize_permissions() returns trigger
language plpgsql set search_path = public
as $$
begin
  if new.is_admin then
    new.permissions := '{}';
  end if;
  return new;
end $$;

drop trigger if exists normalize_permissions on public.employees;
create trigger normalize_permissions before insert or update on public.employees
  for each row execute function public.normalize_permissions();

-- 2) فحص الصلاحية للمستخدم الحالي: المدير يملك كل شيء، والموظف المعطَّل لا يملك شيئاً
create or replace function public.has_permission(p text) returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.employees e
     where e.user_id = auth.uid() and e.is_active
       and (e.is_admin
            or p = any (e.permissions)
            or (p = 'attendance_view' and 'attendance_fix' = any (e.permissions)))
  );
$$;

-- من يرى أسماء الموظفين: المدير، أو من له صلاحية تحتاج الأسماء (الحضور، الإجازات)
create or replace function public.can_view_staff() returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.employees e
     where e.user_id = auth.uid() and e.is_active
       and (e.is_admin or e.permissions && array['attendance_view','attendance_fix','leave_decide']::text[])
  );
$$;

revoke all on function public.has_permission(text) from public, anon;
grant execute on function public.has_permission(text) to authenticated;
revoke all on function public.can_view_staff() from public, anon;
grant execute on function public.can_view_staff() to authenticated;

-- 3) لا يبقى النظام بلا مدير نشط: لا تُسحب صلاحية آخر مدير ولا يُعطَّل
create or replace function public.keep_one_manager() returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if old.is_admin and old.is_active and not (new.is_admin and new.is_active)
     and not exists (
       select 1 from public.employees e
        where e.is_admin and e.is_active and e.id <> old.id
     ) then
    raise exception 'لا يمكن إزالة صلاحية آخر مدير نشط أو تعطيله. عيّن مديراً آخر أولاً.';
  end if;
  return new;
end $$;

drop trigger if exists keep_one_manager on public.employees;
create trigger keep_one_manager before update of is_admin, is_active on public.employees
  for each row execute function public.keep_one_manager();

-- 4) أسماء الموظفين للمشرف: ثلاثة أعمدة فقط، وتظهر لمن له صلاحية تحتاجها
drop view if exists public.staff_public;
create view public.staff_public with (security_barrier = true) as
  select e.id, e.full_name, e.is_active
    from public.employees e
   where public.can_view_staff();
revoke all on public.staff_public from anon;
grant select on public.staff_public to authenticated;

-- 5) الحضور: يرى المشرف سجلات الجميع إذا كانت له صلاحية العرض، ويرى الموظف سجله فقط
drop policy if exists attendance_read_self_or_admin on public.attendance;
drop policy if exists attendance_read on public.attendance;
create policy attendance_read on public.attendance
  for select to authenticated using (
    employee_id in (select id from public.employees where user_id = auth.uid())
    or public.has_permission('attendance_view')
  );

-- الدوام الساري يلزم شاشة اليوم لتحديد الغياب وأيام العطلة
drop policy if exists employee_schedule_history_view on public.employee_schedule_history;
create policy employee_schedule_history_view on public.employee_schedule_history
  for select to authenticated
  using (public.has_permission('attendance_view'));

-- 6) الإجازات: يرى المشرف الطلبات كلها إذا كانت له صلاحية القرار، ويبت فيها بتغيير الحالة فقط
drop policy if exists leave_read on public.leave_requests;
create policy leave_read on public.leave_requests
  for select to authenticated using (
    employee_id in (select id from public.employees where user_id = auth.uid())
    or public.has_permission('leave_decide')
  );

drop policy if exists leave_admin_update on public.leave_requests;
drop policy if exists leave_decide_update on public.leave_requests;
create policy leave_decide_update on public.leave_requests
  for update to authenticated
  using (public.has_permission('leave_decide'))
  with check (public.has_permission('leave_decide'));

-- حارس القرار: المشرف يغيّر الحالة وتاريخ البت فقط، ولا يبت في طلب يخصه
create or replace function public.leave_decide_guard() returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  actor public.employees%rowtype;
begin
  -- المدير لا يُقيَّد، وحذف الحساب يمسح سبب الإجازة بنفسه (account_deletion.sql)
  if public.is_admin() or current_setting('app.account_delete', true) = 'on' then
    return new;
  end if;
  if new.employee_id is distinct from old.employee_id
     or new.start_date is distinct from old.start_date
     or new.end_date is distinct from old.end_date
     or new.reason is distinct from old.reason
     or new.created_at is distinct from old.created_at then
    raise exception 'يمكن للمشرف تغيير حالة الطلب فقط.';
  end if;
  select * into actor from public.employees where user_id = auth.uid() and is_active;
  if found and actor.id = old.employee_id then
    raise exception 'لا يمكنك البت في طلب إجازتك بنفسك.';
  end if;
  return new;
end $$;

drop trigger if exists leave_decide_guard on public.leave_requests;
create trigger leave_decide_guard before update on public.leave_requests
  for each row execute function public.leave_decide_guard();

-- 7) تصحيح الحضور: المدير، أو المشرف الذي يملك صلاحية التصحيح (لا يصحح حضوره بنفسه)
create or replace function public.admin_set_attendance(
  p_employee_id uuid,
  p_work_date   date,
  p_check_in    timestamptz,
  p_check_out   timestamptz,
  p_reason      text
) returns void
language plpgsql security definer set search_path = public
as $$
declare
  actor  public.employees%rowtype;
  emp    public.employees%rowtype;
  sch    public.employee_schedule_history%rowtype;
  reason text := btrim(coalesce(p_reason, ''));
  today  date := (now() at time zone 'Asia/Riyadh')::date;
  in_st  text;
  out_st text;
begin
  select * into actor from public.employees
   where user_id = auth.uid() and is_active;
  if not found or not (actor.is_admin or 'attendance_fix' = any (actor.permissions)) then
    raise exception 'ليس لديك صلاحية لهذه العملية.';
  end if;

  select * into emp from public.employees where id = p_employee_id;
  if not found then
    raise exception 'الموظف غير موجود';
  end if;
  if emp.id = actor.id and not actor.is_admin then
    raise exception 'لا يمكنك تعديل حضورك بنفسك، اطلب ذلك من المدير.';
  end if;

  if char_length(reason) < 3 then
    raise exception 'اكتب سبب التعديل (3 أحرف على الأقل).';
  end if;
  if p_work_date is null or p_work_date > today then
    raise exception 'لا يمكن تسجيل حضور لتاريخ مستقبلي.';
  end if;

  -- السبب يُحفظ مع سطر سجل التغييرات الذي يكتبه المشغّل
  perform set_config('app.audit_reason', reason, true);

  if p_check_in is null and p_check_out is null then
    delete from public.attendance where employee_id = emp.id and work_date = p_work_date;
    return;
  end if;

  if p_check_in is null then
    raise exception 'أدخل وقت الحضور قبل وقت الانصراف.';
  end if;
  if (p_check_in at time zone 'Asia/Riyadh')::date <> p_work_date then
    raise exception 'وقت الحضور يجب أن يقع في تاريخ السجل.';
  end if;
  if p_check_in > now() then
    raise exception 'لا يمكن تسجيل وقت في المستقبل.';
  end if;
  if p_check_out is not null then
    if p_check_out <= p_check_in then
      raise exception 'وقت الانصراف يجب أن يكون بعد وقت الحضور.';
    end if;
    if p_check_out - p_check_in > interval '18 hours' then
      raise exception 'مدة الحضور لا يمكن أن تتجاوز 18 ساعة.';
    end if;
    if p_check_out > now() then
      raise exception 'لا يمكن تسجيل وقت في المستقبل.';
    end if;
  end if;

  sch := public.schedule_on(emp.id, p_work_date);
  if sch.employee_id is null then
    raise exception 'لا يوجد دوام مسجل لهذا الموظف';
  end if;

  in_st := case
    when not (extract(isodow from p_work_date)::int = any (sch.work_days)) then 'off_day'
    when (p_check_in at time zone 'Asia/Riyadh') > p_work_date + sch.work_start + make_interval(mins => sch.grace_minutes) then 'late'
    else 'on_time'
  end;
  if p_check_out is not null then
    out_st := case
      when in_st = 'off_day' then 'off_day'
      when (p_check_out at time zone 'Asia/Riyadh')
           < p_work_date + sch.work_end
             + case when sch.work_end <= sch.work_start then interval '1 day' else interval '0' end
        then 'early'
      else 'on_time'
    end;
  end if;

  insert into public.attendance (
    employee_id, work_date, check_in_at, check_in_status, check_in_distance_m,
    check_out_at, check_out_status, check_out_distance_m,
    correction_reason, corrected_at, corrected_by)
  values (emp.id, p_work_date, p_check_in, in_st, null,
          p_check_out, out_st, null,
          reason, clock_timestamp(), actor.id)
  on conflict (employee_id, work_date) do update set
    check_in_at          = excluded.check_in_at,
    check_in_status      = excluded.check_in_status,
    check_in_distance_m  = null,
    check_out_at         = excluded.check_out_at,
    check_out_status     = excluded.check_out_status,
    check_out_distance_m = null,
    correction_reason    = excluded.correction_reason,
    corrected_at         = excluded.corrected_at,
    corrected_by         = excluded.corrected_by;
end $$;

-- 8) رمز QR: المدير، أو المشرف الذي يملك صلاحية عرض الرمز
create or replace function public.admin_current_qr() returns text
language plpgsql security definer set search_path = public, extensions
as $$
declare
  slot bigint := floor(extract(epoch from now()) / 30)::bigint;
  k    text;
begin
  if not public.has_permission('qr') then
    raise exception 'ليس لديك صلاحية لهذه العملية.';
  end if;
  select qr_key into k from public.secrets where id = 1;
  return 'ATT:' || slot || ':' || encode(hmac(slot::text, k, 'sha256'), 'hex');
end $$;

-- 9) الصلاحيات على الدوال: دوال المشغّلات لا يستدعيها التطبيق، والدوال المتاحة للمشرفين
--    تتحقق من الصلاحية داخلها
revoke all on function public.normalize_permissions() from public, anon, authenticated;
revoke all on function public.keep_one_manager() from public, anon, authenticated;
revoke all on function public.leave_decide_guard() from public, anon, authenticated;
revoke all on function public.admin_current_qr() from public, anon;
grant execute on function public.admin_current_qr() to authenticated;
revoke all on function public.admin_set_attendance(uuid, date, timestamptz, timestamptz, text) from public, anon;
grant execute on function public.admin_set_attendance(uuid, date, timestamptz, timestamptz, text) to authenticated;
