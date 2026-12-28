-- تسجيل تلقائي: كل من ينشئ حساباً في التطبيق يصبح موظفاً نشطاً
-- (المدير يضبط دوامه وراتبه لاحقاً، ويستطيع إيقافه). 2026-12-28
begin;

-- 0) بريد الموظفين: بعض السجلات حُفظ فيها نص الصفحة بعد البريد، فلا يطابق عند الدخول.
--    نُبقي البريد وحده بحروف صغيرة، ونصحّح gamil.com، ونمنع تكرار ذلك بقيد على الصيغة.
update public.employees e
   set email = c.clean
  from (select id, lower(substring(email from '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}')) as clean
          from public.employees) c
 where c.id = e.id and c.clean is not null and e.email is distinct from c.clean
   and not exists (select 1 from public.employees x where x.id <> e.id and lower(x.email) = c.clean);

update public.employees e set email = 'abh58405@gmail.com'
 where e.email = 'abh58405@gamil.com'
   and not exists (select 1 from public.employees x where lower(x.email) = 'abh58405@gmail.com');

alter table public.employees drop constraint if exists employees_email_format;
alter table public.employees add constraint employees_email_format
  check (email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]{2,}$');

-- 1) إشعار المدير بموظف سجّل بنفسه
alter table public.push_outbox drop constraint if exists push_outbox_kind_check;
alter table public.push_outbox add constraint push_outbox_kind_check
  check (kind in ('notice', 'task', 'reminder', 'test', 'newemp'));

create or replace function public.push_render(p_kind text, p_data jsonb, p_lang text,
                                              p_today date default (now() at time zone 'Asia/Riyadh')::date)
returns jsonb language plpgsql stable set search_path = public as $$
declare
  l text := case when p_lang in ('ar', 'en', 'bn', 'hi') then p_lang else 'ar' end;
  title text; body text; url text := 'index.html'; tag text; ttl int := 172800;
  d_from date; d_to date; due text; whenp text;
begin
  if p_kind = 'notice' then
    title := case
      when p_data->>'kind' = 'directive' and (p_data->>'important')::boolean then
        case l when 'en' then 'Important directive' when 'bn' then 'গুরুত্বপূর্ণ নির্দেশনা' when 'hi' then 'महत्वपूर्ण निर्देश' else 'توجيه مهم' end
      when p_data->>'kind' = 'directive' then
        case l when 'en' then 'New directive' when 'bn' then 'নতুন নির্দেশনা' when 'hi' then 'नया निर्देश' else 'توجيه جديد' end
      when (p_data->>'important')::boolean then
        case l when 'en' then 'Important circular' when 'bn' then 'গুরুত্বপূর্ণ বিজ্ঞপ্তি' when 'hi' then 'महत्वपूर्ण परिपत्र' else 'تعميم مهم' end
      else
        case l when 'en' then 'New circular' when 'bn' then 'নতুন বিজ্ঞপ্তি' when 'hi' then 'नया परिपत्र' else 'تعميم جديد' end
    end;
    body := p_data->>'title';
    url := 'index.html#notices';
    tag := 'notice-' || (p_data->>'notice_id');

  elsif p_kind = 'task' then
    d_from := (p_data->>'from')::date;
    d_to := (p_data->>'to')::date;
    due := p_data->>'due';
    if coalesce((p_data->>'multi')::boolean, false) then
      title := case l when 'en' then 'New tasks' when 'bn' then 'নতুন কাজ' when 'hi' then 'नए कार्य' else 'مهام جديدة' end;
      body := case l when 'en' then 'You have new tasks' when 'bn' then 'আপনার জন্য নতুন কাজ আছে'
                     when 'hi' then 'आपके लिए नए कार्य हैं' else 'لديك مهام جديدة' end;
    else
      title := case l when 'en' then 'New task' when 'bn' then 'নতুন কাজ' when 'hi' then 'नया कार्य' else 'مهمة جديدة' end;
      body := p_data->>'title';
    end if;
    whenp := case
      when d_from is distinct from d_to then to_char(d_from, 'DD/MM') || ' – ' || to_char(d_to, 'DD/MM')
      when d_from = p_today then case l when 'en' then 'Today' when 'bn' then 'আজ' when 'hi' then 'आज' else 'اليوم' end
      else to_char(d_from, 'DD/MM')
    end;
    if due is not null then
      whenp := whenp || ' · ' || case l when 'en' then 'by ' || due when 'bn' then due || '-এর মধ্যে'
                                       when 'hi' then due || ' तक' else 'قبل ' || due end;
    end if;
    body := body || E'\n' || whenp;
    url := 'index.html#tasks';

  elsif p_kind = 'reminder' then
    title := case l when 'en' then 'Check-in reminder' when 'bn' then 'হাজিরার রিমাইন্ডার'
                    when 'hi' then 'हाज़िरी रिमाइंडर' else 'تذكير بتسجيل الحضور' end;
    body := replace(case l
      when 'en' then 'Your shift started at {s} and you haven''t checked in yet.'
      when 'bn' then 'আপনার শিফট {s}-এ শুরু হয়েছে, কিন্তু আপনি এখনও হাজিরা দেননি।'
      when 'hi' then 'आपकी शिफ़्ट {s} बजे शुरू हो गई है, पर आपने अभी तक हाज़िरी दर्ज नहीं की है।'
      else 'بدأ دوامك الساعة {s} ولم تسجّل حضورك بعد.' end, '{s}', coalesce(p_data->>'start', ''));
    tag := 'reminder';
    ttl := 3600;

  elsif p_kind = 'newemp' then
    title := case l when 'en' then 'New employee registered' when 'bn' then 'নতুন কর্মী নিবন্ধন করেছেন'
                    when 'hi' then 'नए कर्मचारी ने रजिस्टर किया' else 'موظف جديد سجّل في التطبيق' end;
    body := coalesce(p_data->>'name', '') || ' · ' || coalesce(p_data->>'email', '') || E'\n' || case l
      when 'en' then 'Set their schedule and salary in Employees.'
      when 'bn' then '«কর্মী» থেকে তার সময়সূচি ও বেতন ঠিক করুন।'
      when 'hi' then '«कर्मचारी» में उनका समय और वेतन तय करें।'
      else 'حدّد دوامه وراتبه من «الموظفون».' end;
    url := 'index.html#employees';
    tag := 'newemp-' || coalesce(p_data->>'employee_id', '');

  else -- test
    title := case l when 'en' then 'Test notification' when 'bn' then 'পরীক্ষামূলক নোটিফিকেশন'
                    when 'hi' then 'परीक्षण सूचना' else 'إشعار تجريبي' end;
    body := case l when 'en' then 'Notifications are working on this device.' when 'bn' then 'এই ডিভাইসে নোটিফিকেশন কাজ করছে।'
                   when 'hi' then 'इस डिवाइस पर सूचनाएँ काम कर रही हैं।' else 'الإشعارات تعمل على هذا الجهاز.' end;
    tag := 'test';
    ttl := 600;
  end if;

  return jsonb_build_object('title', title, 'body', coalesce(body, ''), 'url', url, 'tag', tag,
                            'kind', p_kind, 'lang', l, 'ttl', ttl);
end $$;

-- 2) أول دخول: يربط الحساب بسجل الموظف بنفس البريد، وإن لم يوجد سجل يُنشأ تلقائياً
create or replace function public.claim_my_employee() returns json
language plpgsql security definer set search_path = public, auth as $$
declare
  u auth.users%rowtype;
  e public.employees%rowtype;
  v_name text;
begin
  select * into u from auth.users where id = auth.uid();
  if not found or u.email is null then return null; end if;
  select * into e from public.employees where user_id = u.id;
  if not found then
    if u.email_confirmed_at is null then
      raise exception 'البريد الإلكتروني غير مؤكد. أكّده من الرسالة المرسلة إليك ثم سجّل الدخول.';
    end if;
    update public.employees set user_id = u.id
     where lower(email) = lower(u.email) and user_id is null
     returning * into e;
    if not found then
      -- البريد لموظف مربوط بحساب آخر، أو نفس الاسم قبل @ بنطاق آخر (خطأ إملائي مثل gmil.com):
      -- لا يُنشأ سجل ثانٍ، فالتطبيق يقترح تصحيح البريد أو يطلب التواصل مع المدير
      if exists (select 1 from public.employees
                  where split_part(lower(email), '@', 1) = split_part(lower(u.email), '@', 1)) then
        return null;
      end if;
      v_name := nullif(left(btrim(regexp_replace(coalesce(u.raw_user_meta_data->>'full_name', ''), '\s+', ' ', 'g')), 80), '');
      insert into public.employees (user_id, full_name, email)
      values (u.id, coalesce(v_name, split_part(u.email, '@', 1)), lower(u.email))
      on conflict do nothing
      returning * into e;
      if not found then
        -- طلبان في اللحظة نفسها: الثاني يقرأ ما أنشأه الأول
        select * into e from public.employees where user_id = u.id;
        if not found then return null; end if;
      else
        insert into public.push_outbox (employee_id, kind, data)
        select a.id, 'newemp', jsonb_build_object('employee_id', e.id, 'name', e.full_name, 'email', e.email)
          from public.employees a
         where a.is_admin and a.is_active
           and exists (select 1 from public.push_subscriptions s where s.employee_id = a.id)
        on conflict do nothing;
        if found then perform public.push_kick_once(); end if;
      end if;
    end if;
  end if;
  if not e.is_active then raise exception 'حسابك غير مرتبط بموظف نشط.'; end if;
  return row_to_json(e);
end $$;
revoke all on function public.claim_my_employee() from public, anon;
grant execute on function public.claim_my_employee() to authenticated;

-- 3) من أنشأ حساباً من قبل ولم يُضف: يُربط بسجله إن وُجد بنفس البريد، وإلا يُضاف الآن
update public.employees e set user_id = u.id
  from auth.users u
 where e.user_id is null and lower(e.email) = lower(u.email)
   and u.email_confirmed_at is not null
   and not exists (select 1 from public.employees x where x.user_id = u.id);

insert into public.employees (user_id, full_name, email)
select u.id,
       coalesce(nullif(left(btrim(regexp_replace(coalesce(u.raw_user_meta_data->>'full_name', ''), '\s+', ' ', 'g')), 80), ''),
                split_part(u.email, '@', 1)),
       lower(u.email)
  from auth.users u
 where u.email is not null and u.email_confirmed_at is not null
   and (to_jsonb(u)->>'deleted_at') is null
   and not exists (select 1 from public.employees e where e.user_id = u.id)
   and not exists (select 1 from public.employees e
                    where split_part(lower(e.email), '@', 1) = split_part(lower(u.email), '@', 1))
on conflict do nothing;

commit;
notify pgrst, 'reload schema';
