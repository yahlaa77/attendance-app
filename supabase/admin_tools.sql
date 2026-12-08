-- ============================================================
--  أدوات المدير: تصحيح الحضور، سجل التغييرات، والنسخ الاحتياطي
--  يعتمد على schema.sql (attendance, is_admin, record_attendance) وpayroll_leave.sql وpayroll_adjustments.sql.
--  شغّل هذا الملف مرة واحدة من SQL Editor في مشروع Supabase. آمن للتكرار.
--  بعده شغّل supabase/tests/admin_tools_test.sql للتحقق (يُلغى كل شيء في نهايته).
-- ============================================================

-- 1) حقول التصحيح على سجل الحضور
alter table public.attendance add column if not exists correction_reason text;
alter table public.attendance add column if not exists corrected_at timestamptz;
alter table public.attendance add column if not exists corrected_by uuid references public.employees(id) on delete set null;

-- 2) سجل التغييرات: تكتبه المشغّلات (triggers) فقط، ويقرؤه المدير فقط
create table if not exists public.audit_log (
  id          bigint generated always as identity primary key,
  changed_at  timestamptz not null default now(),
  actor_id    uuid references public.employees(id) on delete set null,
  table_name  text not null,
  row_key     text not null,
  action      text not null check (action in ('insert', 'update', 'delete')),
  reason      text,
  old_row     jsonb,
  new_row     jsonb
);
create index if not exists audit_log_changed_idx on public.audit_log (changed_at desc);
alter table public.audit_log enable row level security;
revoke all on public.audit_log from anon, authenticated;
grant select on public.audit_log to authenticated;
drop policy if exists audit_log_admin_read on public.audit_log;
create policy audit_log_admin_read on public.audit_log
  for select to authenticated using (public.is_admin());

-- 3) دالة التسجيل: تحفظ القيم قبل التغيير وبعده. في سجل الموظفين تُخفى الأسماء والبريد ومعرّف الحساب.
create or replace function public.audit_row() returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  actor uuid;
  o     jsonb;
  nw    jsonb;
  rk    text;
  why   text := nullif(current_setting('app.audit_reason', true), '');
begin
  if tg_op <> 'INSERT' then o := to_jsonb(old); end if;
  if tg_op <> 'DELETE' then nw := to_jsonb(new); end if;
  if tg_table_name = 'employees' then
    o  := o  - 'full_name' - 'email' - 'user_id';
    nw := nw - 'full_name' - 'email' - 'user_id';
  end if;
  -- نص سبب الإجازة الذي كتبه الموظف لا يُنسخ إلى السجل، فيبقى في طلب الإجازة نفسه ويُمسح مع الحساب
  if tg_table_name = 'leave_requests' then
    o  := o  - 'reason';
    nw := nw - 'reason';
  end if;
  -- لا يُسجَّل تغيير لا يظهر في السجل (مثل تغيير الاسم وحده، أو مسح سبب الإجازة)
  if tg_op = 'UPDATE' and o is not distinct from nw then
    return null;
  end if;
  rk := case tg_table_name
          when 'attendance'   then coalesce(nw->>'employee_id', o->>'employee_id') || '|' || coalesce(nw->>'work_date', o->>'work_date')
          when 'employee_pay' then coalesce(nw->>'employee_id', o->>'employee_id')
          else coalesce(nw->>'id', o->>'id')
        end;
  select e.id into actor from public.employees e where e.user_id = auth.uid();
  insert into public.audit_log (actor_id, table_name, row_key, action, reason, old_row, new_row)
  values (actor, tg_table_name, rk, lower(tg_op), why, o, nw);
  return null;
end $$;

revoke all on function public.audit_row() from public, anon, authenticated;

drop trigger if exists audit_employees on public.employees;
create trigger audit_employees after insert or update or delete on public.employees
  for each row execute function public.audit_row();

drop trigger if exists audit_employee_pay on public.employee_pay;
create trigger audit_employee_pay after insert or update or delete on public.employee_pay
  for each row execute function public.audit_row();

drop trigger if exists audit_payroll_adjustments on public.payroll_adjustments;
create trigger audit_payroll_adjustments after insert or update or delete on public.payroll_adjustments
  for each row execute function public.audit_row();

drop trigger if exists audit_leave_requests on public.leave_requests;
create trigger audit_leave_requests after insert or update or delete on public.leave_requests
  for each row execute function public.audit_row();

drop trigger if exists audit_settings on public.settings;
create trigger audit_settings after insert or update or delete on public.settings
  for each row execute function public.audit_row();

-- الحضور العادي (تسجيل الموظف بالـQR) لا يُسجَّل؛ يُسجَّل فقط ما يعدّله المدير أو يحذفه
drop trigger if exists audit_attendance_insert on public.attendance;
create trigger audit_attendance_insert after insert on public.attendance
  for each row when (new.corrected_at is not null) execute function public.audit_row();

drop trigger if exists audit_attendance_update on public.attendance;
create trigger audit_attendance_update after update on public.attendance
  for each row when (new.corrected_at is distinct from old.corrected_at) execute function public.audit_row();

drop trigger if exists audit_attendance_delete on public.attendance;
create trigger audit_attendance_delete after delete on public.attendance
  for each row execute function public.audit_row();

-- 4) تصحيح الحضور من المدير: يحسب الحالات بنفس قواعد record_attendance، ويحفظ السبب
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
  admin_row public.employees%rowtype;
  emp       public.employees%rowtype;
  reason    text := btrim(coalesce(p_reason, ''));
  today     date := (now() at time zone 'Asia/Riyadh')::date;
  in_st     text;
  out_st    text;
begin
  select * into admin_row from public.employees
   where user_id = auth.uid() and is_admin and is_active;
  if not found then
    raise exception 'هذه العملية للمدير فقط.';
  end if;

  select * into emp from public.employees where id = p_employee_id;
  if not found then
    raise exception 'الموظف غير موجود';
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

  -- الحالات بنفس قواعد record_attendance: أيام العمل، ومهلة التأخير، ونهاية الدوام
  in_st := case
    when not (extract(isodow from p_work_date)::int = any (emp.work_days)) then 'off_day'
    when (p_check_in at time zone 'Asia/Riyadh') > p_work_date + emp.work_start + make_interval(mins => emp.grace_minutes) then 'late'
    else 'on_time'
  end;
  if p_check_out is not null then
    out_st := case
      when in_st = 'off_day' then 'off_day'
      when (p_check_out at time zone 'Asia/Riyadh')
           < p_work_date + emp.work_end
             + case when emp.work_end <= emp.work_start then interval '1 day' else interval '0' end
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
          reason, clock_timestamp(), admin_row.id)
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

revoke execute on function public.admin_set_attendance(uuid, date, timestamptz, timestamptz, text) from public, anon;
grant execute on function public.admin_set_attendance(uuid, date, timestamptz, timestamptz, text) to authenticated;

-- 5) تنظيف السجل القديم: إزالة نص سبب الإجازة من أي سطر كُتب قبل هذا التعديل (آمن للتكرار)
update public.audit_log
   set old_row = old_row - 'reason',
       new_row = new_row - 'reason'
 where table_name = 'leave_requests'
   and (old_row ->> 'reason' is not null or new_row ->> 'reason' is not null);
