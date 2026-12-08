-- ============================================================
--  المكافآت والخصومات الشهرية: إضافة على قاعدة البيانات الحالية
--  شغّل هذا الملف مرة واحدة من SQL Editor في مشروع Supabase.
--  آمن للتكرار: كل أمر يتحقق من وجود العنصر قبل إنشائه.
--  يجب تشغيل payroll_leave.sql قبله (يعتمد على دالة is_admin).
-- ============================================================

-- بنود يدخلها المدير لكل موظف ولكل شهر (period بصيغة YYYY-MM):
--   bonus     = مكافأة تزيد صافي الراتب
--   deduction = خصم إضافي ينقص صافي الراتب
create table if not exists public.payroll_adjustments (
  id           uuid primary key default gen_random_uuid(),
  employee_id  uuid not null references public.employees(id) on delete cascade,
  period       text not null check (period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  kind         text not null check (kind in ('bonus', 'deduction')),
  amount       numeric(12,2) not null check (amount > 0),
  note         text not null default '' check (char_length(note) <= 200),
  created_at   timestamptz not null default now()
);

create index if not exists payroll_adjustments_period_idx
  on public.payroll_adjustments (period, employee_id);

alter table public.payroll_adjustments enable row level security;
revoke all on public.payroll_adjustments from anon;
grant select, insert, update, delete on public.payroll_adjustments to authenticated;

-- المدير وحده يقرأ هذه البنود ويضيفها ويحذفها
drop policy if exists payroll_adjustments_admin on public.payroll_adjustments;
create policy payroll_adjustments_admin on public.payroll_adjustments
  for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());
