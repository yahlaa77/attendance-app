-- ============================================================
--  حذف الحساب من داخل التطبيق (مطلوب في متجري Apple وGoogle Play)
--  شغّل هذا الملف مرة واحدة من SQL Editor في مشروع Supabase.
--  آمن للتكرار: الدالة تُستبدل إن وُجدت.
--  يعتمد على دالة is_admin من schema.sql وجدول leave_requests من payroll_leave.sql.
-- ============================================================

-- الحساب يُفصل عن سجل الموظف، ثم يُحذف من تسجيل الدخول.
-- نُبقي سجلات الحضور والرواتب والإجازات للفرع (يتطلب بعضها الاحتفاظ به)، لكن بلا اسم أو بريد أو صلة بحساب دخول.
create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = public, auth
as $$
declare
  uid uuid := auth.uid();
  me  public.employees%rowtype;
begin
  if uid is null then
    raise exception 'يجب تسجيل الدخول أولاً';
  end if;

  select * into me from public.employees where user_id = uid for update;
  if found then
    -- لا نترك المنشأة بلا مدير نشط
    if me.is_admin and me.is_active and not exists (
      select 1 from public.employees
       where is_admin and is_active and id <> me.id
    ) then
      raise exception 'لا يمكن حذف حساب المدير الوحيد. أضف مديراً آخر أولاً.';
    end if;

    update public.employees
       set user_id   = null,
           full_name = 'حساب محذوف',
           email     = 'deleted-' || id::text || '@deleted.invalid',
           is_admin  = false,
           is_active = false
     where id = me.id;

    -- نص سبب الإجازة قد يحوي معلومات شخصية فيُمسح، وتبقى التواريخ والحالة للسجل.
    -- العلامة تسمح بهذا المسح وحده لحارس قرارات المشرفين (permissions.sql)
    perform set_config('app.account_delete', 'on', true);
    update public.leave_requests set reason = '' where employee_id = me.id;
    perform set_config('app.account_delete', 'off', true);
  end if;

  -- حذف تسجيل الدخول نفسه. سجل الموظف لم يعد مرتبطاً به، فلا يُحذف معه شيء.
  delete from auth.users where id = uid;
end $$;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
