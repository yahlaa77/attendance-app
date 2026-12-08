-- ============================================================
--  تواريخ السريان للرواتب والدوام
--  كل تغيير في الراتب أو الدوام يُكتب سطراً يبدأ سريانه من تاريخ محدد (valid_from).
--  فيُحسب كل يوم بالقيمة التي كانت سارية فيه، فلا يغيّر تعديلٌ اليوم أشهراً مضت.
--  شغّل هذا الملف بعد admin_tools.sql مرة واحدة من SQL Editor. آمن للتكرار.
--  بعده شغّل supabase/tests/effective_dating_test.sql (يُلغى كل شيء في نهايته).
--
--  التوافق مع النسخة الحالية: أعمدة employees (work_start ... grace_minutes) وجدول employee_pay
--  تبقى كما هي وتعكس القيمة السارية اليوم، فيعمل التطبيق القديم كما هو أثناء الانتقال.
--  أي كتابة مباشرة على هذه الأعمدة من التطبيق القديم تُسجَّل تلقائياً في السجل بتاريخ اليوم.
-- ============================================================

-- 1) سجلات الرواتب والدوام
create table if not exists public.employee_pay_history (
  employee_id     uuid not null references public.employees(id) on delete cascade,
  valid_from      date not null,
  monthly_salary  numeric(12,2) not null check (monthly_salary >= 0),
  created_at      timestamptz not null default now(),
  primary key (employee_id, valid_from)
);

create table if not exists public.employee_schedule_history (
  employee_id    uuid not null references public.employees(id) on delete cascade,
  valid_from     date not null,
  work_start     time not null,
  work_end       time not null,                 -- إذا كانت النهاية أقل من البداية فالوردية ليلية
  work_days      int[] not null check (cardinality(work_days) between 1 and 7
                                        and work_days <@ array[1,2,3,4,5,6,7]),
  grace_minutes  int not null check (grace_minutes >= 0),
  created_at     timestamptz not null default now(),
  primary key (employee_id, valid_from)
);

-- 2) الصلاحيات: المدير وحده يقرأ الرواتب والدوام ويكتبهما، كما في employee_pay
alter table public.employee_pay_history enable row level security;
alter table public.employee_schedule_history enable row level security;
revoke all on public.employee_pay_history from anon;
revoke all on public.employee_schedule_history from anon;
grant select, insert, update, delete on public.employee_pay_history to authenticated;
grant select, insert, update, delete on public.employee_schedule_history to authenticated;

drop policy if exists employee_pay_history_admin on public.employee_pay_history;
create policy employee_pay_history_admin on public.employee_pay_history
  for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

drop policy if exists employee_schedule_history_admin on public.employee_schedule_history;
create policy employee_schedule_history_admin on public.employee_schedule_history
  for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

-- 3) لا يُكتب سريان في المستقبل: التغيير يبدأ من اليوم أو من تاريخ سابق فقط
create or replace function public.check_effective_date() returns trigger
language plpgsql set search_path = public
as $$
begin
  if new.valid_from > (now() at time zone 'Asia/Riyadh')::date then
    raise exception 'لا يمكن أن يسري التغيير بعد اليوم.';
  end if;
  return new;
end $$;

drop trigger if exists check_pay_effective_date on public.employee_pay_history;
create trigger check_pay_effective_date before insert or update on public.employee_pay_history
  for each row execute function public.check_effective_date();

drop trigger if exists check_schedule_effective_date on public.employee_schedule_history;
create trigger check_schedule_effective_date before insert or update on public.employee_schedule_history
  for each row execute function public.check_effective_date();

-- 4) تعبئة السجل من البيانات الحالية (آمن للتكرار): يبدأ السجل من تاريخ إضافة الموظف
insert into public.employee_schedule_history (employee_id, valid_from, work_start, work_end, work_days, grace_minutes)
select e.id, (e.created_at at time zone 'Asia/Riyadh')::date, e.work_start, e.work_end, e.work_days, e.grace_minutes
  from public.employees e
 where not exists (select 1 from public.employee_schedule_history h where h.employee_id = e.id);

insert into public.employee_pay_history (employee_id, valid_from, monthly_salary)
select p.employee_id, (e.created_at at time zone 'Asia/Riyadh')::date, p.monthly_salary
  from public.employee_pay p
  join public.employees e on e.id = p.employee_id
 where not exists (select 1 from public.employee_pay_history h where h.employee_id = p.employee_id);

-- 5) القيمة السارية في يوم معين: آخر سطر بدأ سريانه في ذلك اليوم أو قبله.
--    قبل أول سطر تُستخدم قيمة أول سطر.
create or replace function public.schedule_on(p_employee_id uuid, p_day date)
returns public.employee_schedule_history
language sql stable set search_path = public
as $$
  select h from public.employee_schedule_history h
   where h.employee_id = p_employee_id
   order by (h.valid_from <= p_day) desc,
            case when h.valid_from <= p_day then h.valid_from end desc,
            h.valid_from asc
   limit 1
$$;

create or replace function public.salary_on(p_employee_id uuid, p_day date)
returns numeric
language sql stable set search_path = public
as $$
  select h.monthly_salary from public.employee_pay_history h
   where h.employee_id = p_employee_id
   order by (h.valid_from <= p_day) desc,
            case when h.valid_from <= p_day then h.valid_from end desc,
            h.valid_from asc
   limit 1
$$;

-- 6) المزامنة مع الأعمدة القديمة: أي كتابة مباشرة على أعمدة الدوام في employees أو على employee_pay
--    تُسجَّل سطراً بتاريخ اليوم. الدوال الجديدة تضبط المفتاح app.mirror_sync حين تحدّث الأعمدة
--    نفسها، فلا تُكرَّر الكتابة في السجل.
create or replace function public.sync_schedule_history() returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if current_setting('app.mirror_sync', true) = 'on' then
    return null;
  end if;
  if tg_op = 'UPDATE' and (new.work_start, new.work_end, new.work_days, new.grace_minutes)
       is not distinct from (old.work_start, old.work_end, old.work_days, old.grace_minutes) then
    return null;
  end if;
  insert into public.employee_schedule_history (employee_id, valid_from, work_start, work_end, work_days, grace_minutes)
  values (new.id, (now() at time zone 'Asia/Riyadh')::date, new.work_start, new.work_end, new.work_days, new.grace_minutes)
  on conflict (employee_id, valid_from) do update set
    work_start    = excluded.work_start,
    work_end      = excluded.work_end,
    work_days     = excluded.work_days,
    grace_minutes = excluded.grace_minutes;
  return null;
end $$;

drop trigger if exists sync_schedule_history on public.employees;
create trigger sync_schedule_history
  after insert or update of work_start, work_end, work_days, grace_minutes on public.employees
  for each row execute function public.sync_schedule_history();

create or replace function public.sync_pay_history() returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if current_setting('app.mirror_sync', true) = 'on' then
    return null;
  end if;
  if tg_op = 'UPDATE' and new.monthly_salary is not distinct from old.monthly_salary then
    return null;
  end if;
  insert into public.employee_pay_history (employee_id, valid_from, monthly_salary)
  values (new.employee_id, (now() at time zone 'Asia/Riyadh')::date, new.monthly_salary)
  on conflict (employee_id, valid_from) do update set monthly_salary = excluded.monthly_salary;
  return null;
end $$;

drop trigger if exists sync_pay_history on public.employee_pay;
create trigger sync_pay_history
  after insert or update of monthly_salary on public.employee_pay
  for each row execute function public.sync_pay_history();

-- 7) الكتابة من التطبيق الجديد: تضيف السطر بتاريخ السريان، وتحدّث الأعمدة الحالية إذا كان أحدث سطر
create or replace function public.admin_set_schedule(
  p_employee_id   uuid,
  p_valid_from    date,
  p_work_start    time,
  p_work_end      time,
  p_grace_minutes int,
  p_work_days     int[]
) returns void
language plpgsql security definer set search_path = public
as $$
declare
  latest date;
begin
  if not public.is_admin() then
    raise exception 'هذه العملية للمدير فقط.';
  end if;
  if not exists (select 1 from public.employees where id = p_employee_id) then
    raise exception 'الموظف غير موجود';
  end if;
  if p_valid_from is null or p_valid_from > (now() at time zone 'Asia/Riyadh')::date then
    raise exception 'لا يمكن أن يسري التغيير بعد اليوم.';
  end if;
  if p_work_start is null or p_work_end is null then
    raise exception 'أدخل وقت بداية الدوام ونهايته.';
  end if;
  if p_grace_minutes is null or p_grace_minutes < 0 then
    raise exception 'فترة السماح لا يمكن أن تكون سالبة.';
  end if;
  if p_work_days is null or cardinality(p_work_days) = 0 or not (p_work_days <@ array[1,2,3,4,5,6,7]) then
    raise exception 'اختر يوم عمل واحداً على الأقل.';
  end if;

  insert into public.employee_schedule_history (employee_id, valid_from, work_start, work_end, work_days, grace_minutes)
  values (p_employee_id, p_valid_from, p_work_start, p_work_end, p_work_days, p_grace_minutes)
  on conflict (employee_id, valid_from) do update set
    work_start    = excluded.work_start,
    work_end      = excluded.work_end,
    work_days     = excluded.work_days,
    grace_minutes = excluded.grace_minutes;

  select max(valid_from) into latest from public.employee_schedule_history where employee_id = p_employee_id;
  if latest = p_valid_from then
    perform set_config('app.mirror_sync', 'on', true);
    update public.employees
       set work_start    = p_work_start,
           work_end      = p_work_end,
           work_days     = p_work_days,
           grace_minutes = p_grace_minutes
     where id = p_employee_id;
    perform set_config('app.mirror_sync', 'off', true);
  end if;
end $$;

create or replace function public.admin_set_salary(
  p_employee_id    uuid,
  p_valid_from     date,
  p_monthly_salary numeric
) returns void
language plpgsql security definer set search_path = public
as $$
declare
  latest date;
begin
  if not public.is_admin() then
    raise exception 'هذه العملية للمدير فقط.';
  end if;
  if not exists (select 1 from public.employees where id = p_employee_id) then
    raise exception 'الموظف غير موجود';
  end if;
  if p_valid_from is null or p_valid_from > (now() at time zone 'Asia/Riyadh')::date then
    raise exception 'لا يمكن أن يسري التغيير بعد اليوم.';
  end if;
  if p_monthly_salary is null or p_monthly_salary < 0 then
    raise exception 'الراتب يجب أن يكون رقماً موجباً أو صفراً.';
  end if;

  insert into public.employee_pay_history (employee_id, valid_from, monthly_salary)
  values (p_employee_id, p_valid_from, p_monthly_salary)
  on conflict (employee_id, valid_from) do update set monthly_salary = excluded.monthly_salary;

  select max(valid_from) into latest from public.employee_pay_history where employee_id = p_employee_id;
  if latest = p_valid_from then
    perform set_config('app.mirror_sync', 'on', true);
    insert into public.employee_pay (employee_id, monthly_salary, updated_at)
    values (p_employee_id, p_monthly_salary, now())
    on conflict (employee_id) do update set
      monthly_salary = excluded.monthly_salary,
      updated_at     = excluded.updated_at;
    perform set_config('app.mirror_sync', 'off', true);
  end if;
end $$;

-- 8) تسجيل الحضور: يستخدم الدوام الساري في اليوم نفسه (وفي يوم الحضور عند الانصراف)
create or replace function public.record_attendance(
  p_qr text, p_lat double precision, p_lng double precision, p_accuracy double precision
) returns json
language plpgsql security definer set search_path = public, extensions
as $$
declare
  me        public.employees%rowtype;
  s         public.settings%rowtype;
  sch       public.employee_schedule_history%rowtype;
  att       public.attendance%rowtype;
  k         text;
  slot      bigint;
  dist      double precision;
  local_now timestamp := now() at time zone 'Asia/Riyadh';
  today     date      := (now() at time zone 'Asia/Riyadh')::date;
  dow       int       := extract(isodow from (now() at time zone 'Asia/Riyadh'))::int;
  exp_start timestamp;
  exp_end   timestamp;
  st        text;
  act       text;
begin
  -- 1) الموظف
  select * into me from public.employees where user_id = auth.uid() and is_active;
  if not found then
    raise exception 'حسابك غير مرتبط بموظف نشط';
  end if;

  -- 2) صلاحية رمز QR (الرمز الحالي أو السابق فقط)
  if p_qr !~ '^ATT:[0-9]+:[0-9a-f]{64}$' then
    raise exception 'رمز QR غير صالح';
  end if;
  select qr_key into k from public.secrets where id = 1;
  slot := split_part(p_qr, ':', 2)::bigint;
  if abs(slot - floor(extract(epoch from now()) / 30)) > 1 then
    raise exception 'رمز QR منتهي الصلاحية، امسح الرمز المعروض حالياً';
  end if;
  if encode(hmac(split_part(p_qr, ':', 2), k, 'sha256'), 'hex') <> split_part(p_qr, ':', 3) then
    raise exception 'رمز QR غير صالح';
  end if;

  -- 3) الموقع
  select * into s from public.settings where id = 1;
  if p_accuracy is not null and p_accuracy > s.max_accuracy_m then
    raise exception 'دقة الموقع ضعيفة (% م). فعّل GPS وحاول مرة أخرى', round(p_accuracy);
  end if;
  dist := 2 * 6371000 * asin(least(1, sqrt(
            power(sin(radians(p_lat - s.office_lat) / 2), 2)
          + cos(radians(s.office_lat)) * cos(radians(p_lat))
          * power(sin(radians(p_lng - s.office_lng) / 2), 2))));
  if dist > s.radius_m then
    raise exception 'أنت خارج نطاق الفرع (المسافة تقريباً % م)', round(dist);
  end if;

  -- 4) هل لدى الموظف حضور مفتوح (لم ينصرف بعد)؟ يدعم الورديات الليلية التي تمتد لليوم التالي
  select * into att from public.attendance
   where employee_id = me.id
     and check_in_at is not null and check_out_at is null
     and check_in_at > now() - interval '18 hours'
   order by check_in_at desc
   limit 1;

  if found then
    -- انصراف: نهاية الدوام الساري في يوم الحضور
    sch := public.schedule_on(me.id, att.work_date);
    if sch.employee_id is null then
      raise exception 'لا يوجد دوام مسجل لهذا الموظف';
    end if;
    exp_end := att.work_date + sch.work_end
             + case when sch.work_end <= sch.work_start then interval '1 day' else interval '0' end;
    st := case
            when att.check_in_status = 'off_day' then 'off_day'
            when local_now < exp_end then 'early'
            else 'on_time'
          end;
    update public.attendance
       set check_out_at = now(), check_out_status = st, check_out_distance_m = dist
     where id = att.id;
    act := 'check_out';

  else
    -- حضور جديد: لا يُسمح بتكراره في اليوم نفسه
    if exists (select 1 from public.attendance where employee_id = me.id and work_date = today) then
      raise exception 'تم تسجيل الحضور والانصراف لهذا اليوم';
    end if;

    -- الدوام الساري اليوم: أيام العمل ومهلة التأخير وبداية الوردية
    sch := public.schedule_on(me.id, today);
    if sch.employee_id is null then
      raise exception 'لا يوجد دوام مسجل لهذا الموظف';
    end if;
    exp_start := today + sch.work_start;
    st := case
            when not (dow = any (sch.work_days)) then 'off_day'
            when local_now > exp_start + make_interval(mins => sch.grace_minutes) then 'late'
            else 'on_time'
          end;
    insert into public.attendance (employee_id, work_date, check_in_at, check_in_status, check_in_distance_m)
    values (me.id, today, now(), st, dist);
    act := 'check_in';
  end if;

  return json_build_object('action', act, 'status', st, 'at', now(), 'distance', round(dist));
end $$;

-- 9) تصحيح الحضور من المدير: يحسب الحالات بالدوام الساري في ذلك اليوم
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
  sch       public.employee_schedule_history%rowtype;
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

-- 10) سجل التغييرات: يسجّل السطرين الجديدين، ولا يسجّل تحديث الأعمدة الحالية الذي تفعله الدوال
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
  if current_setting('app.mirror_sync', true) = 'on' then
    return null;
  end if;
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
          when 'employee_pay_history'      then coalesce(nw->>'employee_id', o->>'employee_id') || '|' || coalesce(nw->>'valid_from', o->>'valid_from')
          when 'employee_schedule_history' then coalesce(nw->>'employee_id', o->>'employee_id') || '|' || coalesce(nw->>'valid_from', o->>'valid_from')
          else coalesce(nw->>'id', o->>'id')
        end;
  select e.id into actor from public.employees e where e.user_id = auth.uid();
  insert into public.audit_log (actor_id, table_name, row_key, action, reason, old_row, new_row)
  values (actor, tg_table_name, rk, lower(tg_op), why, o, nw);
  return null;
end $$;

drop trigger if exists audit_employee_pay_history on public.employee_pay_history;
create trigger audit_employee_pay_history after insert or update or delete on public.employee_pay_history
  for each row execute function public.audit_row();

drop trigger if exists audit_employee_schedule_history on public.employee_schedule_history;
create trigger audit_employee_schedule_history after insert or update or delete on public.employee_schedule_history
  for each row execute function public.audit_row();

-- 11) الصلاحيات على الدوال
revoke all on function public.check_effective_date() from public, anon, authenticated;
revoke all on function public.sync_schedule_history() from public, anon, authenticated;
revoke all on function public.sync_pay_history() from public, anon, authenticated;
revoke execute on function public.schedule_on(uuid, date) from public, anon, authenticated;
revoke execute on function public.salary_on(uuid, date) from public, anon, authenticated;
revoke execute on function public.admin_set_schedule(uuid, date, time, time, int, int[]) from public, anon;
grant execute on function public.admin_set_schedule(uuid, date, time, time, int, int[]) to authenticated;
revoke execute on function public.admin_set_salary(uuid, date, numeric) from public, anon;
grant execute on function public.admin_set_salary(uuid, date, numeric) to authenticated;
revoke execute on function public.admin_set_attendance(uuid, date, timestamptz, timestamptz, text) from public, anon;
grant execute on function public.admin_set_attendance(uuid, date, timestamptz, timestamptz, text) to authenticated;
revoke execute on function public.record_attendance(text, double precision, double precision, double precision) from anon;
