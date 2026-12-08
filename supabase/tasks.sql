-- ============================================================
--  المهام اليومية: يوزّع المدير (أو من له صلاحية tasks) مهام كل يوم على الموظفين،
--  ويعلّم الموظف مهامه منجزة في يوم المهمة فقط، ويصحّح المدير ما يلزم.
--  شغّل هذا الملف مرة واحدة من SQL Editor بعد claim_employee.sql. آمن للتكرار.
--  بعده شغّل supabase/tests/tasks_test.sql (يُلغى كل شيء في نهايته).
--
--  القواعد:
--    - تُوزَّع المهمة لليوم أو لأيام قادمة حتى 60 يوماً، ولا تُوزَّع بأثر رجعي.
--    - الموظف يُنجز مهامه في يومها فقط. المدير أو المشرف يصحّح الإنجاز في أي وقت.
--    - المهمة المنجزة لا تُحذف. المهمة غير المنجزة يحذفها من وزّعها.
--    - لا تؤثر المهام في الراتب ولا في المكافآت أو الخصومات.
-- ============================================================

-- 1) الصلاحية الجديدة tasks: تُمنح وتُسحب من المدير وحده، كبقية الصلاحيات
alter table public.employees drop constraint if exists employees_permissions_valid;
alter table public.employees add constraint employees_permissions_valid
  check (permissions <@ array['attendance_view','attendance_fix','leave_decide','qr','tasks']::text[]);

-- أسماء الموظفين تظهر لمن يوزّع المهام، لتعبئة قائمة الاختيار (عرض staff_public)
create or replace function public.can_view_staff() returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.employees e
     where e.user_id = auth.uid() and e.is_active
       and (e.is_admin or e.permissions && array['attendance_view','attendance_fix','leave_decide','tasks']::text[])
  );
$$;

-- 2) جدول المهام: مهمة لموظف في يوم عمل محدد
create table if not exists public.daily_tasks (
  id           uuid primary key default gen_random_uuid(),
  employee_id  uuid not null references public.employees(id) on delete cascade,
  work_date    date not null,
  title        text not null check (length(btrim(title)) between 1 and 200),
  details      text check (details is null or length(details) <= 1000),
  done_at      timestamptz,
  created_by   uuid references auth.users(id) on delete set null,
  created_at   timestamptz not null default now()
);
create index if not exists daily_tasks_day_idx on public.daily_tasks (work_date, employee_id);

alter table public.daily_tasks enable row level security;
revoke all on public.daily_tasks from anon, authenticated;
grant select on public.daily_tasks to authenticated;

-- القراءة: الموظف يرى مهامه، ومن يوزّع المهام يرى الكل. لا كتابة مباشرة، والتعديل كله عبر الدوال أدناه
drop policy if exists daily_tasks_read on public.daily_tasks;
create policy daily_tasks_read on public.daily_tasks
  for select to authenticated using (
    employee_id in (select id from public.employees where user_id = auth.uid())
    or public.has_permission('tasks')
  );

-- سجل التغييرات: كل توزيع وإنجاز وحذف يُسجَّل
drop trigger if exists audit_daily_tasks on public.daily_tasks;
create trigger audit_daily_tasks after insert or update or delete on public.daily_tasks
  for each row execute function public.audit_row();

-- 3) توزيع مهمة على موظف نشط: المدير أو من له صلاحية tasks
create or replace function public.admin_add_task(
  p_employee_id uuid, p_work_date date, p_title text, p_details text default null
) returns uuid
language plpgsql security definer set search_path = public
as $$
declare
  v_today   date := (now() at time zone 'Asia/Riyadh')::date;
  v_title   text := btrim(coalesce(p_title, ''));
  v_details text := nullif(btrim(coalesce(p_details, '')), '');
  v_id      uuid;
begin
  if not (public.is_admin() or public.has_permission('tasks')) then
    raise exception 'ليس لديك صلاحية لهذه العملية.';
  end if;
  if p_work_date is null or p_work_date < v_today or p_work_date > v_today + 60 then
    raise exception 'تاريخ المهمة يجب أن يكون اليوم أو خلال 60 يوماً قادمة.';
  end if;
  if length(v_title) = 0 or length(v_title) > 200 then
    raise exception 'عنوان المهمة مطلوب، ولا يتجاوز 200 حرف.';
  end if;
  if v_details is not null and length(v_details) > 1000 then
    raise exception 'تفاصيل المهمة لا تتجاوز 1000 حرف.';
  end if;
  if not exists (select 1 from public.employees where id = p_employee_id and is_active) then
    raise exception 'الموظف غير موجود أو غير فعّال.';
  end if;

  insert into public.daily_tasks (employee_id, work_date, title, details, created_by)
  values (p_employee_id, p_work_date, v_title, v_details, auth.uid())
  returning id into v_id;
  return v_id;
end $$;

-- 4) حذف مهمة لم تُنجَز بعد. المهمة المنجزة تبقى سجلاً
create or replace function public.admin_delete_task(p_task_id uuid) returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not (public.is_admin() or public.has_permission('tasks')) then
    raise exception 'ليس لديك صلاحية لهذه العملية.';
  end if;
  delete from public.daily_tasks where id = p_task_id and done_at is null;
  if not found then
    raise exception 'لا يمكن حذف هذه المهمة (منجزة أو غير موجودة).';
  end if;
end $$;

-- 5) تصحيح الإنجاز من المدير أو المشرف، في أي يوم
create or replace function public.admin_set_task_done(p_task_id uuid, p_done boolean) returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not (public.is_admin() or public.has_permission('tasks')) then
    raise exception 'ليس لديك صلاحية لهذه العملية.';
  end if;
  update public.daily_tasks
     set done_at = case when coalesce(p_done, false) then coalesce(done_at, now()) else null end
   where id = p_task_id;
  if not found then
    raise exception 'المهمة غير موجودة.';
  end if;
end $$;

-- 6) إنجاز الموظف لمهامه: مهامه هو فقط، وفي يومها فقط
create or replace function public.task_set_done(p_task_id uuid, p_done boolean) returns void
language plpgsql security definer set search_path = public
as $$
declare
  v_today date := (now() at time zone 'Asia/Riyadh')::date;
  v_day   date;
begin
  if auth.uid() is null then
    raise exception 'يجب تسجيل الدخول أولاً';
  end if;
  select dt.work_date into v_day
    from public.daily_tasks dt
    join public.employees e on e.id = dt.employee_id
   where dt.id = p_task_id and e.user_id = auth.uid() and e.is_active
   for update of dt;
  if not found then
    raise exception 'المهمة غير موجودة.';
  end if;
  if v_day <> v_today then
    raise exception 'لا يمكن تعديل إلا مهام اليوم.';
  end if;
  update public.daily_tasks
     set done_at = case when coalesce(p_done, false) then coalesce(done_at, now()) else null end
   where id = p_task_id;
end $$;

revoke all on function public.admin_add_task(uuid, date, text, text) from public, anon;
revoke all on function public.admin_delete_task(uuid) from public, anon;
revoke all on function public.admin_set_task_done(uuid, boolean) from public, anon;
revoke all on function public.task_set_done(uuid, boolean) from public, anon;
grant execute on function public.admin_add_task(uuid, date, text, text) to authenticated;
grant execute on function public.admin_delete_task(uuid) to authenticated;
grant execute on function public.admin_set_task_done(uuid, boolean) to authenticated;
grant execute on function public.task_set_done(uuid, boolean) to authenticated;
