-- ============================================================
--  الرواتب والإجازات والتقارير: إضافة على قاعدة البيانات الحالية
--  شغّل هذا الملف مرة واحدة من SQL Editor في مشروع Supabase.
--  آمن للتكرار: كل أمر يتحقق من وجود العنصر قبل إنشائه.
--  للمشروع الجديد: شغّل schema.sql أولاً ثم هذا الملف.
-- ============================================================

-- 1) بريد المدير لاستقبال طلبات الإجازة والتقارير
alter table public.settings add column if not exists manager_email text;
update public.settings
   set manager_email = 'darbcoffee.su@gmail.com'
 where id = 1 and manager_email is null;

-- 2) الراتب الشهري لكل موظف: يقرؤه المدير فقط
create table if not exists public.employee_pay (
  employee_id     uuid primary key references public.employees(id) on delete cascade,
  monthly_salary  numeric(12,2) not null default 0 check (monthly_salary >= 0),
  updated_at      timestamptz not null default now()
);
alter table public.employee_pay enable row level security;
revoke all on public.employee_pay from anon;
grant select, insert, update, delete on public.employee_pay to authenticated;

drop policy if exists employee_pay_admin on public.employee_pay;
create policy employee_pay_admin on public.employee_pay
  for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

-- 3) طلبات الإجازة: الموظف يرى طلباته ويرسل طلباً جديداً، والمدير يرى الكل ويقرر
create table if not exists public.leave_requests (
  id           uuid primary key default gen_random_uuid(),
  employee_id  uuid not null references public.employees(id) on delete cascade,
  start_date   date not null,
  end_date     date not null,
  reason       text not null default '',
  status       text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  created_at   timestamptz not null default now(),
  decided_at   timestamptz,
  constraint leave_dates_valid check (end_date >= start_date)
);
alter table public.leave_requests enable row level security;
revoke all on public.leave_requests from anon;
grant select, insert, update, delete on public.leave_requests to authenticated;

drop policy if exists leave_read on public.leave_requests;
create policy leave_read on public.leave_requests
  for select to authenticated
  using (
    employee_id in (select id from public.employees where user_id = auth.uid())
    or public.is_admin()
  );

drop policy if exists leave_insert on public.leave_requests;
create policy leave_insert on public.leave_requests
  for insert to authenticated
  with check (
    (employee_id in (select id from public.employees where user_id = auth.uid() and is_active)
      and status = 'pending')
    or public.is_admin()
  );

drop policy if exists leave_admin_update on public.leave_requests;
create policy leave_admin_update on public.leave_requests
  for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());

drop policy if exists leave_admin_delete on public.leave_requests;
create policy leave_admin_delete on public.leave_requests
  for delete to authenticated
  using (public.is_admin());
