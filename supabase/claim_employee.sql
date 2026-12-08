-- ============================================================
--  ربط حساب الدخول بسجل الموظف عند أول دخول. شغّله بعد static_qr.sql.
--  المدير يضيف بريد الموظف أولاً، ثم ينشئ الموظف حسابه بالبريد نفسه ويؤكده.
--  الدالة تربط الحساب بسجل الموظف فقط إذا كان البريد مؤكداً، والسجل فعّالاً وغير مربوط بحساب آخر.
--  المطابقة لا تفرّق بين الأحرف الكبيرة والصغيرة ولا تتجاهل المسافات الطرفية.
-- ============================================================
create or replace function public.claim_my_employee() returns json
language plpgsql security definer set search_path = public, auth
as $$
declare
  uid          uuid := auth.uid();
  mail         text;
  confirmed_at timestamptz;
  emp          public.employees%rowtype;
begin
  if uid is null then
    raise exception 'يجب تسجيل الدخول أولاً';
  end if;

  -- 1) الحساب مربوط بسجل أصلاً: يُعاد السجل كما هو
  select * into emp from public.employees where user_id = uid;
  if found then
    return row_to_json(emp);
  end if;

  -- 2) البريد يجب أن يكون مؤكداً حتى لا يدّعي أحد بريد غيره
  select lower(btrim(email)), email_confirmed_at into mail, confirmed_at
    from auth.users where id = uid;
  if mail is null or confirmed_at is null then
    raise exception 'البريد الإلكتروني غير مؤكد. أكّده من الرسالة المرسلة إليك ثم سجّل الدخول.';
  end if;

  -- 3) سجل فعّال بالبريد نفسه وغير مربوط بأي حساب
  select * into emp from public.employees
   where lower(btrim(email)) = mail and user_id is null and is_active
   order by created_at
   limit 1
   for update;
  if not found then
    return null;
  end if;

  update public.employees set user_id = uid where id = emp.id returning * into emp;
  return row_to_json(emp);
end $$;

revoke all on function public.claim_my_employee() from public, anon;
grant execute on function public.claim_my_employee() to authenticated;
