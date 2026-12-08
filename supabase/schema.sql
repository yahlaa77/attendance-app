-- ============================================================
--  نظام الحضور والانصراف - إعداد قاعدة البيانات (Supabase)
--  شغّل هذا الملف مرة واحدة من SQL Editor في مشروع جديد
-- ============================================================

create extension if not exists pgcrypto;

-- ---------- الجداول ----------

-- إعدادات الفرع (صف واحد فقط لأن لديكم فرعاً واحداً)
create table if not exists public.settings (
  id              int primary key default 1 check (id = 1),
  office_name     text not null default 'الفرع',
  office_lat      double precision not null,
  office_lng      double precision not null,
  radius_m        int not null default 15,     -- نطاق التسجيل بالمتر
  max_accuracy_m  int not null default 100     -- أقصى خطأ مقبول في تحديد الموقع
);

-- مفتاح توقيع رموز QR (لا يصل إليه أي عميل مباشرة)
create table if not exists public.secrets (
  id      int primary key default 1 check (id = 1),
  qr_key  text not null
);

-- الموظفون: كل موظف له دوامه الخاص
create table if not exists public.employees (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid unique references auth.users(id) on delete set null,
  full_name      text not null,
  email          text not null unique,
  is_admin       boolean not null default false,
  is_active      boolean not null default true,
  work_start     time not null default '08:00',
  work_end       time not null default '20:00',                  -- إذا كانت النهاية أقل من البداية فالوردية ليلية
  grace_minutes  int not null default 5,
  work_days      int[] not null default '{1,2,3,4,5,6,7}',       -- 1=الاثنين ... 7=الأحد
  created_at     timestamptz not null default now()
);

-- سجل الحضور: سجل واحد لكل موظف في كل يوم (تاريخ بداية الوردية)
create table if not exists public.attendance (
  id                    uuid primary key default gen_random_uuid(),
  employee_id           uuid not null references public.employees(id) on delete cascade,
  work_date             date not null,
  check_in_at           timestamptz,
  check_in_status       text,      -- on_time | late | off_day
  check_in_distance_m   double precision,
  check_out_at          timestamptz,
  check_out_status      text,      -- on_time | early | off_day
  check_out_distance_m  double precision,
  unique (employee_id, work_date)
);

-- ---------- البيانات الأولية ----------
-- إحداثيات مدخل الفرع من Google Maps. يمكن تغييرها لاحقاً من شاشة "إعدادات الفرع".
insert into public.settings (id, office_name, office_lat, office_lng, radius_m)
values (1, 'DARB | Coffee', 20.476423, 45.579114, 15)
on conflict (id) do nothing;

insert into public.secrets (id, qr_key)
values (1, encode(gen_random_bytes(32), 'hex'))
on conflict (id) do nothing;

-- ---------- الصلاحيات (Row Level Security) ----------
alter table public.settings   enable row level security;
alter table public.secrets    enable row level security;
alter table public.employees  enable row level security;
alter table public.attendance enable row level security;

revoke all on public.secrets from anon, authenticated;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.employees
    where user_id = auth.uid() and is_admin and is_active
  );
$$;

create policy settings_read on public.settings
  for select to authenticated using (true);
create policy settings_admin_update on public.settings
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

create policy employees_read_self_or_admin on public.employees
  for select to authenticated using (user_id = auth.uid() or public.is_admin());
create policy employees_admin_insert on public.employees
  for insert to authenticated with check (public.is_admin());
create policy employees_admin_update on public.employees
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

create policy attendance_read_self_or_admin on public.attendance
  for select to authenticated using (
    employee_id in (select id from public.employees where user_id = auth.uid())
    or public.is_admin()
  );
-- لا توجد سياسة كتابة على attendance: الكتابة تتم عبر الدالة record_attendance فقط

-- ---------- ربط حساب الدخول بسجل الموظف تلقائياً ----------
-- الموظف يُضاف أولاً من لوحة المدير، ثم يسجّل بالبريد نفسه
create or replace function public.link_employee_on_signup() returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  -- نربط الحساب بسجل الموظف بعد تأكيد البريد فقط، حتى لا يستطيع أحد حجز بريد غيره
  if new.email_confirmed_at is not null then
    update public.employees
       set user_id = new.id
     where lower(email) = lower(new.email) and user_id is null;
  end if;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
drop trigger if exists on_auth_user_linked on auth.users;
create trigger on_auth_user_linked
  after insert or update of email_confirmed_at on auth.users
  for each row execute function public.link_employee_on_signup();

-- ---------- رمز QR المتغير كل 30 ثانية (للمدير فقط) ----------
create or replace function public.admin_current_qr() returns text
language plpgsql security definer set search_path = public, extensions
as $$
declare
  slot bigint := floor(extract(epoch from now()) / 30)::bigint;
  k    text;
begin
  if not public.is_admin() then
    raise exception 'هذه الخدمة للمدير فقط';
  end if;
  select qr_key into k from public.secrets where id = 1;
  return 'ATT:' || slot || ':' || encode(hmac(slot::text, k, 'sha256'), 'hex');
end $$;

-- ---------- تسجيل الحضور والانصراف (يتحقق من QR والموقع والوقت على الخادم) ----------
create or replace function public.record_attendance(
  p_qr text, p_lat double precision, p_lng double precision, p_accuracy double precision
) returns json
language plpgsql security definer set search_path = public, extensions
as $$
declare
  me        public.employees%rowtype;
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
    -- انصراف
    exp_end := att.work_date + me.work_end
             + case when me.work_end <= me.work_start then interval '1 day' else interval '0' end;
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

    exp_start := today + me.work_start;
    st := case
            when not (dow = any (me.work_days)) then 'off_day'
            when local_now > exp_start + make_interval(mins => me.grace_minutes) then 'late'
            else 'on_time'
          end;
    insert into public.attendance (employee_id, work_date, check_in_at, check_in_status, check_in_distance_m)
    values (me.id, today, now(), st, dist);
    act := 'check_in';
  end if;

  return json_build_object('action', act, 'status', st, 'at', now(), 'distance', round(dist));
end $$;

revoke execute on function public.admin_current_qr() from anon;
revoke execute on function public.record_attendance(text, double precision, double precision, double precision) from anon;

-- ---------- صلاحيات المستخدم المسجّل (تعمل مع سياسات RLS أعلاه) ----------
-- Supabase لا تمنح هذه الصلاحيات تلقائياً للجداول الجديدة، وبدونها يظهر الخطأ: permission denied for table employees
grant usage on schema public to anon, authenticated;
grant select, insert, update on public.employees to authenticated;
grant select on public.attendance to authenticated;
grant select, update on public.settings to authenticated;
grant execute on function public.is_admin() to authenticated;
grant execute on function public.admin_current_qr() to authenticated;
grant execute on function public.record_attendance(text, double precision, double precision, double precision) to authenticated;

-- ---------- أول مدير ----------
-- شغّل هذا السطر بعد الملف، ثم سجّل الدخول من التطبيق بالبريد نفسه:
-- insert into public.employees (full_name, email, is_admin)
-- values ('اسم المدير', 'manager@example.com', true);

-- ---------- إذا كنت قد شغّلت النسخة السابقة فقط ----------
-- update public.settings set office_name = 'DARB | Coffee', office_lat = 20.476423,
--   office_lng = 45.579114, radius_m = 15 where id = 1;
-- ثم أعد تشغيل دالة record_attendance من هذا الملف (من create or replace إلى end $$;).
