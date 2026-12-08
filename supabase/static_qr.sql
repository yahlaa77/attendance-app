-- ============================================================
--  رمز QR ثابت بدل الرمز المتغير كل 30 ثانية. شغّله بعد permissions.sql (آخر ملف في الترتيب).
--  الرمز مشتق من سر الفرع (secrets.qr_key) فلا يُزوَّر دون السر، ولا يتغيّر مع الزمن.
--  تنبيه: من يلتقط صورة للرمز يستطيع استعماله لاحقاً من أي مكان، والضابط الباقي هو نطاق GPS.
--  الرموز القديمة (ATT:<رقم الفترة>:<hmac>) تُرفض بعد تشغيل هذا الملف.
-- ============================================================

-- 1) الرمز الثابت: ATT:<hmac-sha256 بصيغة hex>. التسمية 'static-qr' تفصله عن أي استعمال آخر للسر
create or replace function public.static_qr_token() returns text
language plpgsql stable security definer set search_path = public, extensions
as $$
declare
  k text;
begin
  select qr_key into k from public.secrets where id = 1;
  return 'ATT:' || encode(hmac('static-qr', k, 'sha256'), 'hex');
end $$;

-- الدالة الداخلية: لا يستدعيها التطبيق مباشرة، بل تستدعيها الدوال المحمية في هذا الملف
revoke all on function public.static_qr_token() from public, anon, authenticated;

-- 2) عرض الرمز: المدير، أو المشرف الذي يملك صلاحية qr (التحقق داخل الدالة كما كان)
create or replace function public.admin_current_qr() returns text
language plpgsql security definer set search_path = public, extensions
as $$
begin
  if not public.has_permission('qr') then
    raise exception 'ليس لديك صلاحية لهذه العملية.';
  end if;
  return public.static_qr_token();
end $$;

revoke all on function public.admin_current_qr() from public, anon;
grant execute on function public.admin_current_qr() to authenticated;

-- 3) تسجيل الحضور: أُلغي الفحص الزمني لرمز QR، ويُقارن الرمز المُرسل بالرمز الثابت.
--    بقية الدالة (الموقع، الدوام الساري، الحضور والانصراف) كما هي في effective_dating.sql.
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

  -- 2) رمز QR: يجب أن يطابق الرمز الثابت للفرع تماماً (الرموز القديمة والمعدّلة تُرفض)
  if p_qr is null or p_qr is distinct from public.static_qr_token() then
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

revoke execute on function public.record_attendance(text, double precision, double precision, double precision) from anon;
