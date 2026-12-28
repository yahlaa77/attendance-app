-- صلاحية جديدة «التقرير اليومي والمشاريع» يمنحها المدير لمن يشاء من المشرفين
-- صاحبها يقرأ التقارير، ويضيف المشاريع ويعدّلها ويكتب ملاحظاتها. الحذف للمدير وحده
-- 2026-12-29
begin;

alter table public.employees drop constraint if exists employees_permissions_valid;
alter table public.employees add constraint employees_permissions_valid
  check (permissions <@ array['attendance_view', 'attendance_fix', 'leave_decide', 'qr', 'tasks', 'notices', 'reports']::text[]);

-- التقارير: القراءة لصاحب الصلاحية، والكتابة للمدير (وClaude عبر publish_daily_report)
drop policy if exists daily_reports_read on public.daily_reports;
create policy daily_reports_read on public.daily_reports for select to authenticated
  using (public.has_permission('reports'));

-- المشاريع
drop policy if exists projects_admin on public.projects;
drop policy if exists projects_read on public.projects;
drop policy if exists projects_insert on public.projects;
drop policy if exists projects_update on public.projects;
drop policy if exists projects_delete on public.projects;
create policy projects_read on public.projects for select to authenticated
  using (public.has_permission('reports'));
create policy projects_insert on public.projects for insert to authenticated
  with check (public.has_permission('reports'));
create policy projects_update on public.projects for update to authenticated
  using (public.has_permission('reports')) with check (public.has_permission('reports'));
create policy projects_delete on public.projects for delete to authenticated
  using (public.is_admin());

-- ملاحظات المشاريع
drop policy if exists project_updates_admin on public.project_updates;
drop policy if exists project_updates_read on public.project_updates;
drop policy if exists project_updates_insert on public.project_updates;
drop policy if exists project_updates_manage on public.project_updates;
create policy project_updates_read on public.project_updates for select to authenticated
  using (public.has_permission('reports'));
create policy project_updates_insert on public.project_updates for insert to authenticated
  with check (public.has_permission('reports'));
create policy project_updates_manage on public.project_updates for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- إشعار التقرير الجديد يصل للمدير ولكل من لديه الصلاحية
create or replace function public.push_on_report() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and new.html is not distinct from old.html and new.title is not distinct from old.title then
    return null;
  end if;
  insert into public.push_outbox (employee_id, kind, data)
  select a.id, 'report', jsonb_build_object('date', new.report_date, 'title', new.title)
    from public.employees a
   where a.is_active and (a.is_admin or 'reports' = any (a.permissions))
     and exists (select 1 from public.push_subscriptions s where s.employee_id = a.id)
  on conflict do nothing;
  if found then perform public.push_kick_once(); end if;
  return null;
end $$;
revoke all on function public.push_on_report() from public, anon, authenticated;

-- طلب صاحب التطبيق: المشرفون الحاليون (رمضان وعبدالله بنيان وإبراهيم) يرون الصفحة
update public.employees
   set permissions = array_append(permissions, 'reports')
 where is_active and not is_admin and cardinality(permissions) > 0
   and not ('reports' = any (permissions));

commit;
