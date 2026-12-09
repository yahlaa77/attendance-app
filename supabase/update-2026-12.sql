-- =====================================================================
-- تحديث قاعدة بيانات تطبيق الحضور والانصراف (ديسمبر 2026)
-- يُشغَّل على القاعدة الحالية (ملفات supabase/*.sql في المستودع) مرة واحدة،
-- ويمكن تشغيله أكثر من مرة دون ضرر. كله في معاملة واحدة: إن فشل جزء لا يتغير شيء.
--
-- المرحلة 1 (يحتاجها index.html الجديد):
--   صلاحيات المشرفين، قائمة أسماء الموظفين للمشرف، سجل الرواتب والدوام بتاريخ سريان،
--   المهام اليومية، ربط الحساب عند أول دخول، رمز QR ثابت، حماية آخر مدير.
-- المرحلة 2 (الإضافات الجديدة):
--   التعاميم والتوجيهات مع تأكيد الاطّلاع، وقت تسليم المهمة وملاحظة الإنجاز
--   والتوزيع على عدة أيام، تاريخ إيقاف الموظف لحساب الرواتب.
-- =====================================================================

begin;

-- =====================================================================
-- المرحلة 1
-- =====================================================================

-- ---------- 1) صلاحيات المشرفين ----------
alter table public.employees add column if not exists permissions text[] not null default '{}';
alter table public.employees drop constraint if exists employees_permissions_valid;
alter table public.employees add constraint employees_permissions_valid
  check (permissions <@ array['attendance_view', 'attendance_fix', 'leave_decide', 'qr', 'tasks', 'notices']::text[]);

-- الموظف الحالي (النشط) المرتبط بحساب الدخول
create or replace function public.current_employee_id() returns uuid
language sql stable security definer set search_path = public as $$
  select id from public.employees where user_id = auth.uid() and is_active limit 1
$$;

-- المدير يملك كل الصلاحيات، وتصحيح الحضور يتضمن عرضه
create or replace function public.has_permission(p text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.employees e
    where e.user_id = auth.uid() and e.is_active
      and (e.is_admin or p = any (e.permissions)
           or (p = 'attendance_view' and 'attendance_fix' = any (e.permissions)))
  )
$$;

-- لا يُترك الفرع بلا مدير نشط
create or replace function public.employees_keep_last_manager() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.is_admin and old.is_active
     and (tg_op = 'DELETE' or not (new.is_admin and new.is_active))
     and not exists (select 1 from public.employees where is_admin and is_active and id <> old.id) then
    raise exception 'لا يمكن إزالة صلاحية آخر مدير نشط أو تعطيله.';
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists employees_keep_last_manager on public.employees;
create trigger employees_keep_last_manager before update or delete on public.employees
  for each row execute function public.employees_keep_last_manager();

-- أسماء الموظفين للمشرف والمدير فقط (جدول الموظفين لا يعرض للمشرف إلا صفه)
create or replace view public.staff_public as
  select e.id, e.full_name, e.is_active
  from public.employees e
  where public.is_admin()
     or exists (select 1 from public.employees me
                where me.user_id = auth.uid() and me.is_active and cardinality(me.permissions) > 0);
revoke all on public.staff_public from anon;
grant select on public.staff_public to authenticated;

-- ---------- 2) سجل التغييرات: مفاتيح السطور للجداول الجديدة ----------
-- (نفس الدالة في admin_tools.sql مع حالتي سجل الرواتب وسجل الدوام)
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
          when 'employee_pay_history' then coalesce(nw->>'employee_id', o->>'employee_id') || '|' || coalesce(nw->>'valid_from', o->>'valid_from')
          when 'employee_schedule_history' then coalesce(nw->>'employee_id', o->>'employee_id') || '|' || coalesce(nw->>'valid_from', o->>'valid_from')
          else coalesce(nw->>'id', o->>'id')
        end;
  select e.id into actor from public.employees e where e.user_id = auth.uid();
  insert into public.audit_log (actor_id, table_name, row_key, action, reason, old_row, new_row)
  values (actor, tg_table_name, rk, lower(tg_op), why, o, nw);
  return null;
end $$;
revoke all on function public.audit_row() from public, anon, authenticated;

-- ---------- 3) سجل الرواتب والدوام بتاريخ سريان ----------
-- كل تغيير يسري من تاريخ محدد، والأيام قبله تبقى بقيمها السابقة
create table if not exists public.employee_pay_history (
  employee_id    uuid not null references public.employees(id) on delete cascade,
  valid_from     date not null,
  monthly_salary numeric(12,2) not null check (monthly_salary >= 0),
  created_at     timestamptz not null default now(),
  primary key (employee_id, valid_from)
);
create table if not exists public.employee_schedule_history (
  employee_id   uuid not null references public.employees(id) on delete cascade,
  valid_from    date not null,
  work_start    time not null,
  work_end      time not null,
  work_days     int[] not null check (cardinality(work_days) > 0 and work_days <@ array[1,2,3,4,5,6,7]),
  grace_minutes int not null check (grace_minutes >= 0),
  created_at    timestamptz not null default now(),
  primary key (employee_id, valid_from)
);

-- السطر الأول لكل موظف موجود: الدوام الحالي والراتب الحالي من يوم إضافته
insert into public.employee_schedule_history (employee_id, valid_from, work_start, work_end, work_days, grace_minutes)
select e.id, (e.created_at at time zone 'Asia/Riyadh')::date, e.work_start, e.work_end, e.work_days, e.grace_minutes
from public.employees e
on conflict do nothing;
insert into public.employee_pay_history (employee_id, valid_from, monthly_salary)
select p.employee_id, (e.created_at at time zone 'Asia/Riyadh')::date, p.monthly_salary
from public.employee_pay p join public.employees e on e.id = p.employee_id
on conflict do nothing;

alter table public.employee_pay_history enable row level security;
alter table public.employee_schedule_history enable row level security;
revoke all on public.employee_pay_history, public.employee_schedule_history from anon, authenticated;
grant select on public.employee_pay_history, public.employee_schedule_history to authenticated;
drop policy if exists pay_history_admin_read on public.employee_pay_history;
create policy pay_history_admin_read on public.employee_pay_history
  for select to authenticated using (public.is_admin());
drop policy if exists schedule_history_read on public.employee_schedule_history;
create policy schedule_history_read on public.employee_schedule_history
  for select to authenticated using (public.is_admin() or public.has_permission('attendance_view'));

drop trigger if exists audit_employee_pay_history on public.employee_pay_history;
create trigger audit_employee_pay_history after insert or update or delete on public.employee_pay_history
  for each row execute function public.audit_row();
drop trigger if exists audit_employee_schedule_history on public.employee_schedule_history;
create trigger audit_employee_schedule_history after insert or update or delete on public.employee_schedule_history
  for each row execute function public.audit_row();

-- الدوام والراتب الساريان في يوم معين: آخر سطر بدأ في ذلك اليوم أو قبله، وقبل أول سطر يُستخدم أول سطر
create or replace function public.schedule_on(p_employee_id uuid, p_day date)
returns public.employee_schedule_history
language sql stable set search_path = public as $$
  select h.* from public.employee_schedule_history h
  where h.employee_id = p_employee_id
  order by (h.valid_from <= p_day) desc,
           case when h.valid_from <= p_day then h.valid_from end desc,
           h.valid_from
  limit 1
$$;
create or replace function public.salary_on(p_employee_id uuid, p_day date)
returns numeric
language sql stable set search_path = public as $$
  select h.monthly_salary from public.employee_pay_history h
  where h.employee_id = p_employee_id
  order by (h.valid_from <= p_day) desc,
           case when h.valid_from <= p_day then h.valid_from end desc,
           h.valid_from
  limit 1
$$;

-- موظف جديد: أول سطر دوام بتاريخ اليوم
create or replace function public.employees_init_schedule() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.employee_schedule_history (employee_id, valid_from, work_start, work_end, work_days, grace_minutes)
  values (new.id, (now() at time zone 'Asia/Riyadh')::date, new.work_start, new.work_end, new.work_days, new.grace_minutes)
  on conflict do nothing;
  return null;
end $$;
drop trigger if exists employees_init_schedule on public.employees;
create trigger employees_init_schedule after insert on public.employees
  for each row execute function public.employees_init_schedule();

-- المدير: تغيير الراتب من تاريخ (اليوم أو قبله)
create or replace function public.admin_set_salary(p_employee_id uuid, p_valid_from date, p_monthly_salary numeric)
returns void language plpgsql security definer set search_path = public as $$
declare v_today date := (now() at time zone 'Asia/Riyadh')::date;
begin
  if not public.is_admin() then raise exception 'هذه العملية للمدير فقط.'; end if;
  if not exists (select 1 from public.employees where id = p_employee_id) then raise exception 'الموظف غير موجود'; end if;
  if p_valid_from is null or p_valid_from > v_today then raise exception 'لا يمكن أن يسري التغيير بعد اليوم.'; end if;
  if p_monthly_salary is null or p_monthly_salary < 0 then raise exception 'الراتب يجب أن يكون رقماً موجباً.'; end if;
  insert into public.employee_pay_history (employee_id, valid_from, monthly_salary)
  values (p_employee_id, p_valid_from, round(p_monthly_salary, 2))
  on conflict (employee_id, valid_from) do update set monthly_salary = excluded.monthly_salary;
  -- جدول الراتب الحالي يبقى مطابقاً للراتب الساري اليوم
  insert into public.employee_pay (employee_id, monthly_salary, updated_at)
  values (p_employee_id, public.salary_on(p_employee_id, v_today), now())
  on conflict (employee_id) do update set monthly_salary = excluded.monthly_salary, updated_at = now();
end $$;

-- المدير: تغيير الدوام من تاريخ (اليوم أو قبله)
create or replace function public.admin_set_schedule(
  p_employee_id uuid, p_valid_from date, p_work_start time, p_work_end time,
  p_grace_minutes int, p_work_days int[])
returns void language plpgsql security definer set search_path = public as $$
declare
  v_today date := (now() at time zone 'Asia/Riyadh')::date;
  s public.employee_schedule_history;
begin
  if not public.is_admin() then raise exception 'هذه العملية للمدير فقط.'; end if;
  if not exists (select 1 from public.employees where id = p_employee_id) then raise exception 'الموظف غير موجود'; end if;
  if p_valid_from is null or p_valid_from > v_today then raise exception 'لا يمكن أن يسري التغيير بعد اليوم.'; end if;
  if coalesce(cardinality(p_work_days), 0) = 0 then raise exception 'اختر يوم دوام واحداً على الأقل.'; end if;
  insert into public.employee_schedule_history (employee_id, valid_from, work_start, work_end, work_days, grace_minutes)
  values (p_employee_id, p_valid_from, p_work_start, p_work_end,
          (select array_agg(distinct d order by d) from unnest(p_work_days) d), greatest(coalesce(p_grace_minutes, 0), 0))
  on conflict (employee_id, valid_from) do update set
    work_start = excluded.work_start, work_end = excluded.work_end,
    work_days = excluded.work_days, grace_minutes = excluded.grace_minutes;
  -- أعمدة الدوام في جدول الموظفين تبقى مطابقة للدوام الساري اليوم
  s := public.schedule_on(p_employee_id, v_today);
  update public.employees
     set work_start = s.work_start, work_end = s.work_end, work_days = s.work_days, grace_minutes = s.grace_minutes
   where id = p_employee_id;
end $$;

-- ---------- 4) ربط الحساب بسجل الموظف عند أول دخول ----------
create or replace function public.claim_my_employee() returns json
language plpgsql security definer set search_path = public, auth as $$
declare
  u auth.users%rowtype;
  e public.employees%rowtype;
begin
  select * into u from auth.users where id = auth.uid();
  if not found then return null; end if;
  select * into e from public.employees where user_id = u.id;
  if not found then
    if u.email_confirmed_at is null then
      raise exception 'البريد الإلكتروني غير مؤكد. أكّده من الرسالة المرسلة إليك ثم سجّل الدخول.';
    end if;
    update public.employees set user_id = u.id
     where lower(email) = lower(u.email) and user_id is null
     returning * into e;
    if not found then return null; end if;
  end if;
  if not e.is_active then raise exception 'حسابك غير مرتبط بموظف نشط.'; end if;
  return row_to_json(e);
end $$;

-- ---------- 5) رمز QR ثابت (لمن يملك صلاحية qr) ----------
-- الرمز الثابت هو ATT:0:<توقيع>. التحقق من الموقع على الخادم يبقى كما هو.
-- لتغيير الرمز (إن تسرّبت صورته): update public.secrets set qr_key = encode(gen_random_bytes(32), 'hex');
create or replace function public.admin_current_qr() returns text
language plpgsql security definer set search_path = public, extensions
as $$
declare k text;
begin
  if not public.has_permission('qr') then
    raise exception 'ليس لديك صلاحية لهذه العملية.';
  end if;
  select qr_key into k from public.secrets where id = 1;
  return 'ATT:0:' || encode(hmac('0', k, 'sha256'), 'hex');
end $$;

-- تسجيل الحضور: كما في schema.sql، مع قبول الرمز الثابت، والدوام الساري في يوم الوردية
create or replace function public.record_attendance(
  p_qr text, p_lat double precision, p_lng double precision, p_accuracy double precision
) returns json
language plpgsql security definer set search_path = public, extensions
as $$
declare
  me        public.employees%rowtype;
  sch       public.employee_schedule_history%rowtype;
  s         public.settings%rowtype;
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

  -- 2) رمز QR: الرمز الثابت (0)، أو رمز متغير حالي/سابق من النسخة القديمة للتطبيق
  if p_qr !~ '^ATT:[0-9]+:[0-9a-f]{64}$' then
    raise exception 'رمز QR غير صالح';
  end if;
  select qr_key into k from public.secrets where id = 1;
  slot := split_part(p_qr, ':', 2)::bigint;
  if slot <> 0 and abs(slot - floor(extract(epoch from now()) / 30)) > 1 then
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

  -- 4) حضور مفتوح (لم ينصرف بعد)؟ يدعم الورديات الليلية التي تمتد لليوم التالي
  select * into att from public.attendance
   where employee_id = me.id
     and check_in_at is not null and check_out_at is null
     and check_in_at > now() - interval '18 hours'
   order by check_in_at desc
   limit 1;

  if found then
    -- انصراف: بدوام يوم الوردية
    sch := public.schedule_on(me.id, att.work_date);
    if sch.employee_id is null then
      sch.work_start := me.work_start; sch.work_end := me.work_end;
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

    sch := public.schedule_on(me.id, today);
    if sch.employee_id is null then
      sch.work_start := me.work_start; sch.work_days := me.work_days; sch.grace_minutes := me.grace_minutes;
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

-- ---------- 6) عرض الحضور وتصحيحه للمشرف ----------
drop policy if exists attendance_read_self_or_admin on public.attendance;
create policy attendance_read_self_or_admin on public.attendance
  for select to authenticated using (
    employee_id in (select id from public.employees where user_id = auth.uid())
    or public.is_admin()
    or public.has_permission('attendance_view')
  );

-- تصحيح الحضور: كما في admin_tools.sql، لمن يملك attendance_fix، ولا يصحح أحد حضوره بنفسه إلا المدير،
-- والحالات تُحسب بالدوام الساري في يوم السجل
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
  select * into actor from public.employees where user_id = auth.uid() and is_active;
  if not found or not public.has_permission('attendance_fix') then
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
    sch.work_start := emp.work_start; sch.work_end := emp.work_end;
    sch.work_days := emp.work_days; sch.grace_minutes := emp.grace_minutes;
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

-- ---------- 7) قرارات الإجازة للمشرف ----------
drop policy if exists leave_read on public.leave_requests;
create policy leave_read on public.leave_requests
  for select to authenticated
  using (
    employee_id in (select id from public.employees where user_id = auth.uid())
    or public.is_admin()
    or public.has_permission('leave_decide')
  );
drop policy if exists leave_admin_update on public.leave_requests;
create policy leave_admin_update on public.leave_requests
  for update to authenticated
  using (public.is_admin() or public.has_permission('leave_decide'))
  with check (public.is_admin() or public.has_permission('leave_decide'));

-- المشرف يغيّر الحالة فقط، ولا يبت في طلبه. لا ينطبق داخل دوال الخادم (مثل حذف الحساب)
create or replace function public.leave_supervisor_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  if current_user::text not in ('authenticated', 'anon') or public.is_admin() then
    return new;
  end if;
  if new.employee_id = public.current_employee_id() then
    raise exception 'لا يمكنك البت في طلب إجازتك بنفسك.';
  end if;
  if new.employee_id is distinct from old.employee_id or new.start_date is distinct from old.start_date
     or new.end_date is distinct from old.end_date or new.reason is distinct from old.reason
     or new.created_at is distinct from old.created_at then
    raise exception 'يمكن للمشرف تغيير حالة الطلب فقط.';
  end if;
  return new;
end $$;
drop trigger if exists leave_supervisor_guard on public.leave_requests;
create trigger leave_supervisor_guard before update on public.leave_requests
  for each row execute function public.leave_supervisor_guard();

-- ---------- 8) المهام اليومية ----------
create table if not exists public.daily_tasks (
  id          uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.employees(id) on delete cascade,
  work_date   date not null,
  title       text not null check (char_length(title) between 1 and 200),
  details     text check (details is null or char_length(details) <= 1000),
  due_time    time,
  done_at     timestamptz,
  done_note   text check (done_note is null or char_length(done_note) <= 500),
  created_by  uuid references public.employees(id) on delete set null,
  created_at  timestamptz not null default now()
);
-- لمن شغّل نسخة سابقة من الجدول
alter table public.daily_tasks add column if not exists due_time time;
alter table public.daily_tasks add column if not exists done_note text;
create index if not exists daily_tasks_day_idx on public.daily_tasks (work_date, employee_id);

alter table public.daily_tasks enable row level security;
revoke all on public.daily_tasks from anon, authenticated;
grant select on public.daily_tasks to authenticated;
drop policy if exists daily_tasks_read on public.daily_tasks;
create policy daily_tasks_read on public.daily_tasks
  for select to authenticated
  using (employee_id = public.current_employee_id() or public.has_permission('tasks'));

drop trigger if exists audit_daily_tasks on public.daily_tasks;
create trigger audit_daily_tasks after insert or update or delete on public.daily_tasks
  for each row execute function public.audit_row();

-- إلغاء الإنجاز يمسح ملاحظته
create or replace function public.daily_tasks_clear_note() returns trigger
language plpgsql as $$
begin
  if new.done_at is null then new.done_note := null; end if;
  return new;
end $$;
drop trigger if exists daily_tasks_clear_note on public.daily_tasks;
create trigger daily_tasks_clear_note before update on public.daily_tasks
  for each row execute function public.daily_tasks_clear_note();

-- توزيع مهمة على موظف ليوم واحد
create or replace function public.admin_add_task(
  p_employee_id uuid, p_work_date date, p_title text, p_details text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_today date := (now() at time zone 'Asia/Riyadh')::date;
  v_title text := btrim(coalesce(p_title, ''));
  v_details text := nullif(btrim(coalesce(p_details, '')), '');
  v_id uuid;
begin
  if not public.has_permission('tasks') then raise exception 'ليس لديك صلاحية لهذه العملية.'; end if;
  if p_work_date is null or p_work_date < v_today or p_work_date > v_today + 60 then
    raise exception 'تاريخ المهمة يجب أن يكون اليوم أو خلال 60 يوماً قادمة.';
  end if;
  if v_title = '' or char_length(v_title) > 200 then raise exception 'عنوان المهمة مطلوب، ولا يتجاوز 200 حرف.'; end if;
  if v_details is not null and char_length(v_details) > 1000 then raise exception 'تفاصيل المهمة لا تتجاوز 1000 حرف.'; end if;
  if not exists (select 1 from public.employees where id = p_employee_id and is_active) then
    raise exception 'الموظف غير موجود';
  end if;
  insert into public.daily_tasks (employee_id, work_date, title, details, created_by)
  values (p_employee_id, p_work_date, v_title, v_details, public.current_employee_id())
  returning id into v_id;
  return v_id;
end $$;

-- توزيع مهمة على عدة موظفين وعدة أيام دفعة واحدة (كلها أو لا شيء)، مع وقت تسليم اختياري
create or replace function public.admin_add_tasks(
  p_employee_ids uuid[], p_from date, p_to date, p_title text,
  p_details text default null, p_due_time time default null, p_work_days_only boolean default false)
returns integer language plpgsql security definer set search_path = public as $$
declare
  v_today date := (now() at time zone 'Asia/Riyadh')::date;
  v_title text := btrim(coalesce(p_title, ''));
  v_details text := nullif(btrim(coalesce(p_details, '')), '');
  v_count integer;
begin
  if not public.has_permission('tasks') then raise exception 'ليس لديك صلاحية لهذه العملية.'; end if;
  if v_title = '' or char_length(v_title) > 200 then raise exception 'عنوان المهمة مطلوب، ولا يتجاوز 200 حرف.'; end if;
  if v_details is not null and char_length(v_details) > 1000 then raise exception 'تفاصيل المهمة لا تتجاوز 1000 حرف.'; end if;
  if p_from is null or p_from < v_today or p_from > v_today + 60 then
    raise exception 'تاريخ المهمة يجب أن يكون اليوم أو خلال 60 يوماً قادمة.';
  end if;
  if p_to is null or p_to < p_from or p_to > v_today + 60 then raise exception 'نطاق تواريخ المهمة غير صحيح.'; end if;
  if coalesce(cardinality(p_employee_ids), 0) = 0
     or exists (select 1 from unnest(p_employee_ids) x(id)
                where not exists (select 1 from public.employees e where e.id = x.id and e.is_active)) then
    raise exception 'الموظف غير موجود';
  end if;

  insert into public.daily_tasks (employee_id, work_date, title, details, due_time, created_by)
  select e.id, d.day, v_title, v_details, p_due_time, public.current_employee_id()
  from (select distinct x as id from unnest(p_employee_ids) x) e
  cross join lateral (select g::date as day from generate_series(p_from, p_to, interval '1 day') g) d
  where not coalesce(p_work_days_only, false)
     or extract(isodow from d.day)::int = any (coalesce(
          (public.schedule_on(e.id, d.day)).work_days,
          (select w.work_days from public.employees w where w.id = e.id)));
  get diagnostics v_count = row_count;
  if v_count = 0 then raise exception 'لا توجد أيام دوام للموظفين المختارين في هذه الفترة.'; end if;
  return v_count;
end $$;

-- الموظف: إنجاز مهمته (مهام اليوم فقط) مع ملاحظة اختيارية
create or replace function public.task_set_done(p_task_id uuid, p_done boolean, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_me uuid := public.current_employee_id();
  v_task public.daily_tasks%rowtype;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  select * into v_task from public.daily_tasks where id = p_task_id and employee_id = v_me;
  if v_me is null or not found then raise exception 'المهمة غير موجودة.'; end if;
  if v_task.work_date <> (now() at time zone 'Asia/Riyadh')::date then
    raise exception 'لا يمكن تعديل إلا مهام اليوم.';
  end if;
  if v_note is not null and char_length(v_note) > 500 then raise exception 'ملاحظة الإنجاز لا تتجاوز 500 حرف.'; end if;
  update public.daily_tasks
     set done_at = case when p_done then coalesce(done_at, now()) end,
         done_note = case when p_done then v_note end
   where id = p_task_id;
end $$;

-- المدير والمشرف: تغيير حالة الإنجاز
create or replace function public.admin_set_task_done(p_task_id uuid, p_done boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.has_permission('tasks') then raise exception 'ليس لديك صلاحية لهذه العملية.'; end if;
  update public.daily_tasks set done_at = case when p_done then coalesce(done_at, now()) end
   where id = p_task_id;
  if not found then raise exception 'المهمة غير موجودة.'; end if;
end $$;

-- المدير والمشرف: حذف مهمة لم تُنجز (المنجزة تبقى ليبقى أثرها)
create or replace function public.admin_delete_task(p_task_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.has_permission('tasks') then raise exception 'ليس لديك صلاحية لهذه العملية.'; end if;
  delete from public.daily_tasks where id = p_task_id and done_at is null;
  if not found then raise exception 'لا يمكن حذف هذه المهمة (منجزة أو غير موجودة).'; end if;
end $$;

-- =====================================================================
-- المرحلة 2
-- =====================================================================

-- ---------- 9) تاريخ إيقاف الموظف ----------
alter table public.employees add column if not exists deactivated_on date;

-- الموقوفون حالياً: التاريخ من سجل التغييرات، وإلا آخر يوم حضور، وإلا يوم الإضافة
update public.employees e
set deactivated_on = coalesce(
  (select (max(a.changed_at) at time zone 'Asia/Riyadh')::date
     from public.audit_log a
    where a.table_name = 'employees' and a.action = 'update'
      and a.row_key = e.id::text
      and coalesce((a.old_row->>'is_active')::boolean, false)
      and not coalesce((a.new_row->>'is_active')::boolean, true)),
  (select max(t.work_date) from public.attendance t where t.employee_id = e.id),
  (e.created_at at time zone 'Asia/Riyadh')::date)
where not e.is_active and e.deactivated_on is null;

-- يُكتب تلقائياً عند الإيقاف، ويُمسح عند إعادة التفعيل، ولا يُعدَّل يدوياً
create or replace function public.employees_track_deactivation() returns trigger
language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    new.deactivated_on := case when new.is_active then null else (now() at time zone 'Asia/Riyadh')::date end;
  elsif old.is_active and not new.is_active then
    new.deactivated_on := (now() at time zone 'Asia/Riyadh')::date;
  elsif new.is_active then
    new.deactivated_on := null;
  else
    new.deactivated_on := old.deactivated_on;
  end if;
  return new;
end $$;
drop trigger if exists employees_track_deactivation on public.employees;
create trigger employees_track_deactivation
  before insert or update of is_active, deactivated_on on public.employees
  for each row execute function public.employees_track_deactivation();

-- ---------- 10) التعاميم والتوجيهات ----------
create table if not exists public.notices (
  id          uuid primary key default gen_random_uuid(),
  kind        text not null default 'circular' check (kind in ('circular', 'directive')),
  title       text not null check (char_length(btrim(title)) between 1 and 200),
  body        text not null default '' check (char_length(body) <= 4000),
  important   boolean not null default false,
  audience    text not null check (audience in ('all', 'selected')),
  created_by  uuid references public.employees(id) on delete set null,
  created_at  timestamptz not null default now(),
  archived_at timestamptz,
  archived_by uuid references public.employees(id) on delete set null
);
create index if not exists notices_created_idx on public.notices (created_at desc);

-- المستلمون عند الإرسال ("الجميع": كل الموظفين النشطين غير المديرين عدا المرسل)
create table if not exists public.notice_recipients (
  notice_id   uuid not null references public.notices(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  primary key (notice_id, employee_id)
);
create index if not exists notice_recipients_employee_idx on public.notice_recipients (employee_id);

-- تأكيد الاطّلاع: سطر واحد لكل موظف لكل تعميم، ولا يُعدَّل ولا يُحذف
create table if not exists public.notice_reads (
  notice_id   uuid not null references public.notices(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  read_at     timestamptz not null default now(),
  primary key (notice_id, employee_id)
);
create index if not exists notice_reads_employee_idx on public.notice_reads (employee_id);

-- القراءة المباشرة لمن يملك صلاحية التعاميم (للنسخة الاحتياطية)، والكتابة عبر الدوال فقط
alter table public.notices enable row level security;
alter table public.notice_recipients enable row level security;
alter table public.notice_reads enable row level security;
revoke all on public.notices, public.notice_recipients, public.notice_reads from anon, authenticated;
grant select on public.notices, public.notice_recipients, public.notice_reads to authenticated;
drop policy if exists notices_read on public.notices;
create policy notices_read on public.notices for select to authenticated using (public.has_permission('notices'));
drop policy if exists notice_recipients_read on public.notice_recipients;
create policy notice_recipients_read on public.notice_recipients for select to authenticated using (public.has_permission('notices'));
drop policy if exists notice_reads_read on public.notice_reads;
create policy notice_reads_read on public.notice_reads for select to authenticated using (public.has_permission('notices'));

drop trigger if exists audit_notices on public.notices;
create trigger audit_notices after insert or update or delete on public.notices
  for each row execute function public.audit_row();

-- هل التعميم موجّه لهذا الموظف؟ (غير مؤرشف، وليس هو المرسل، وللجميع أو هو من المستلمين)
create or replace function public.notice_is_for(p_notice_id uuid, p_employee_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.notices n
    where n.id = p_notice_id and n.archived_at is null
      and n.created_by is distinct from p_employee_id
      and (n.audience = 'all'
           or exists (select 1 from public.notice_recipients x
                      where x.notice_id = n.id and x.employee_id = p_employee_id))
  )
$$;

-- الموظف: تعاميمه، غير المقروء أولاً ثم المهم ثم الأحدث
create or replace function public.my_notices()
returns table (id uuid, kind text, title text, body text, important boolean,
               created_at timestamptz, sender_name text, read_at timestamptz)
language sql stable security definer set search_path = public as $$
  select n.id, n.kind, n.title, n.body, n.important, n.created_at, s.full_name, r.read_at
  from public.notices n
  join public.employees me on me.id = public.current_employee_id() and not me.is_admin
  left join public.employees s on s.id = n.created_by
  left join public.notice_reads r on r.notice_id = n.id and r.employee_id = me.id
  where public.notice_is_for(n.id, me.id)
  order by (r.read_at is null) desc, n.important desc, n.created_at desc
  limit 50
$$;

-- الموظف: "اطّلعت"
create or replace function public.notice_mark_read(p_notice_id uuid)
returns timestamptz language plpgsql security definer set search_path = public as $$
declare v_me uuid := public.current_employee_id(); v_at timestamptz;
begin
  if v_me is null then raise exception 'حسابك غير مرتبط بموظف نشط.'; end if;
  if not public.notice_is_for(p_notice_id, v_me) then raise exception 'التعميم غير موجود.'; end if;
  insert into public.notice_reads (notice_id, employee_id) values (p_notice_id, v_me)
  on conflict do nothing;
  select r.read_at into v_at from public.notice_reads r
  where r.notice_id = p_notice_id and r.employee_id = v_me;
  return v_at;
end $$;

-- المدير والمشرف: الإرسال، ويعيد عدد المستلمين
create or replace function public.admin_send_notice(
  p_kind text, p_title text, p_body text, p_important boolean, p_employee_ids uuid[] default null)
returns integer language plpgsql security definer set search_path = public as $$
declare
  v_me uuid := public.current_employee_id();
  v_title text := btrim(coalesce(p_title, ''));
  v_body text := btrim(coalesce(p_body, ''));
  v_all boolean := coalesce(cardinality(p_employee_ids), 0) = 0;
  v_id uuid;
  v_count integer;
begin
  if v_me is null or not public.has_permission('notices') then raise exception 'ليس لديك صلاحية لهذه العملية.'; end if;
  if v_title = '' or char_length(v_title) > 200 then raise exception 'عنوان التعميم مطلوب، ولا يتجاوز 200 حرف.'; end if;
  if char_length(v_body) > 4000 then raise exception 'نص التعميم لا يتجاوز 4000 حرف.'; end if;
  if not v_all and exists (
    select 1 from unnest(p_employee_ids) x(id)
    where not exists (select 1 from public.employees e where e.id = x.id and e.is_active)
  ) then
    raise exception 'الموظف غير موجود';
  end if;

  insert into public.notices (kind, title, body, important, audience, created_by)
  values (case when p_kind = 'directive' then 'directive' else 'circular' end,
          v_title, v_body, coalesce(p_important, false), case when v_all then 'all' else 'selected' end, v_me)
  returning notices.id into v_id;

  insert into public.notice_recipients (notice_id, employee_id)
  select v_id, e.id from public.employees e
  where e.is_active and not e.is_admin and e.id <> v_me
    and (v_all or e.id = any (p_employee_ids));
  get diagnostics v_count = row_count;
  if v_count = 0 then raise exception 'لا يوجد موظفون لإرسال التعميم إليهم.'; end if;
  return v_count;
end $$;

-- المدير والمشرف: قائمة المرسلة مع من اطّلع ومن لم يطّلع
create or replace function public.admin_list_notices(p_include_archived boolean default false)
returns table (id uuid, kind text, title text, body text, important boolean, audience text,
               created_by uuid, sender_name text, created_at timestamptz, archived_at timestamptz,
               recipients jsonb)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.has_permission('notices') then raise exception 'ليس لديك صلاحية لهذه العملية.'; end if;
  return query
  select n.id, n.kind, n.title, n.body, n.important, n.audience, n.created_by, s.full_name,
         n.created_at, n.archived_at,
         coalesce((
           select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'read_at', r.read_at)
                            order by r.read_at nulls last, p.full_name)
           from public.employees p
           left join public.notice_reads r on r.notice_id = n.id and r.employee_id = p.id
           where r.employee_id is not null
              or exists (select 1 from public.notice_recipients x
                         where x.notice_id = n.id and x.employee_id = p.id)
         ), '[]'::jsonb)
  from public.notices n
  left join public.employees s on s.id = n.created_by
  where p_include_archived or n.archived_at is null
  order by n.created_at desc
  limit 100;
end $$;

-- الأرشفة: المدير لأي تعميم، والمشرف لما أرسله فقط. لا يوجد حذف حتى يبقى أثر الاطّلاع
create or replace function public.admin_archive_notice(p_notice_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_me uuid := public.current_employee_id();
  v_owner uuid;
begin
  if v_me is null or not public.has_permission('notices') then raise exception 'ليس لديك صلاحية لهذه العملية.'; end if;
  select n.created_by into v_owner from public.notices n where n.id = p_notice_id and n.archived_at is null;
  if not found then raise exception 'التعميم غير موجود.'; end if;
  if not public.is_admin() and v_owner is distinct from v_me then
    raise exception 'يمكن للمشرف أرشفة ما أرسله فقط.';
  end if;
  update public.notices set archived_at = now(), archived_by = v_me where id = p_notice_id;
end $$;

-- =====================================================================
-- الصلاحيات على الدوال
-- =====================================================================
do $$
declare f text;
begin
  -- دوال يستدعيها التطبيق: للمستخدمين المسجّلين فقط
  foreach f in array array[
    'public.current_employee_id()', 'public.has_permission(text)', 'public.claim_my_employee()',
    'public.admin_current_qr()', 'public.record_attendance(text, double precision, double precision, double precision)',
    'public.admin_set_attendance(uuid, date, timestamptz, timestamptz, text)',
    'public.admin_set_salary(uuid, date, numeric)', 'public.admin_set_schedule(uuid, date, time, time, int, int[])',
    'public.admin_add_task(uuid, date, text, text)',
    'public.admin_add_tasks(uuid[], date, date, text, text, time, boolean)',
    'public.task_set_done(uuid, boolean, text)', 'public.admin_set_task_done(uuid, boolean)',
    'public.admin_delete_task(uuid)', 'public.my_notices()', 'public.notice_mark_read(uuid)',
    'public.admin_send_notice(text, text, text, boolean, uuid[])', 'public.admin_list_notices(boolean)',
    'public.admin_archive_notice(uuid)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  -- دوال داخلية: لا تُستدعى من التطبيق مباشرة
  foreach f in array array[
    'public.schedule_on(uuid, date)', 'public.salary_on(uuid, date)', 'public.notice_is_for(uuid, uuid)',
    'public.employees_keep_last_manager()', 'public.employees_init_schedule()',
    'public.employees_track_deactivation()', 'public.leave_supervisor_guard()',
    'public.daily_tasks_clear_note()'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;

commit;

-- تحديث ذاكرة واجهة Supabase بالجداول والدوال الجديدة
notify pgrst, 'reload schema';
