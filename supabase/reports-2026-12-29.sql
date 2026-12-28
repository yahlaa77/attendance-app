-- صفحة المدراء: التقرير اليومي والمشاريع الجارية. يكتبها Claude عبر رابط Supabase، ويقرؤها المدراء فقط
-- 2026-12-29
begin;

create or replace function public.touch_updated_at() returns trigger
language plpgsql set search_path = public as $$
begin
  new.updated_at := now();
  return new;
end $$;

-- 1) التقارير اليومية: تقرير واحد لكل يوم، ويُستبدل إن أُرسل مرة أخرى
create table if not exists public.daily_reports (
  id          uuid primary key default gen_random_uuid(),
  report_date date not null unique,
  title       text not null default '' check (length(title) <= 200),
  html        text not null check (length(html) between 1 and 600000),
  source      text not null default 'claude' check (source in ('claude', 'app')),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
drop trigger if exists daily_reports_touch on public.daily_reports;
create trigger daily_reports_touch before update on public.daily_reports
  for each row execute function public.touch_updated_at();

-- 2) المشاريع وتحديثاتها
create table if not exists public.projects (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(btrim(name)) between 1 and 120),
  status      text not null default 'active' check (status in ('planned', 'active', 'blocked', 'done')),
  progress    int  not null default 0 check (progress between 0 and 100),
  owner       text check (owner is null or length(owner) <= 80),
  due_date    date,
  next_step   text check (next_step is null or length(next_step) <= 500),
  summary     text check (summary is null or length(summary) <= 2000),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  updated_by  text not null default 'app' check (updated_by in ('app', 'claude'))
);
create unique index if not exists projects_name_key on public.projects (lower(btrim(name)));
drop trigger if exists projects_touch on public.projects;
create trigger projects_touch before update on public.projects
  for each row execute function public.touch_updated_at();

create table if not exists public.project_updates (
  id          bigint generated always as identity primary key,
  project_id  uuid not null references public.projects(id) on delete cascade,
  body        text not null check (length(btrim(body)) between 1 and 2000),
  source      text not null default 'app' check (source in ('app', 'claude')),
  author      text check (author is null or length(author) <= 80),
  created_at  timestamptz not null default now()
);
create index if not exists project_updates_project_idx on public.project_updates (project_id, created_at desc);

-- 3) الصلاحيات: المدراء فقط، قراءة وكتابة
alter table public.daily_reports enable row level security;
alter table public.projects enable row level security;
alter table public.project_updates enable row level security;
drop policy if exists daily_reports_admin on public.daily_reports;
create policy daily_reports_admin on public.daily_reports for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists projects_admin on public.projects;
create policy projects_admin on public.projects for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists project_updates_admin on public.project_updates;
create policy project_updates_admin on public.project_updates for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
revoke all on public.daily_reports, public.projects, public.project_updates from anon;
grant select, insert, update, delete on public.daily_reports, public.projects, public.project_updates to authenticated;

-- 4) إشعار للمدراء عند وصول تقرير جديد أو تحديثه
alter table public.push_outbox drop constraint if exists push_outbox_kind_check;
alter table public.push_outbox add constraint push_outbox_kind_check
  check (kind in ('notice', 'task', 'reminder', 'test', 'newemp', 'report'));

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

  elsif p_kind = 'report' then
    title := case l when 'en' then 'Daily report is ready' when 'bn' then 'দৈনিক প্রতিবেদন প্রস্তুত'
                    when 'hi' then 'दैनिक रिपोर्ट तैयार है' else 'التقرير اليومي جاهز' end;
    body := coalesce(nullif(p_data->>'title', ''), to_char((p_data->>'date')::date, 'DD/MM/YYYY'));
    url := 'index.html#reports';
    tag := 'report-' || coalesce(p_data->>'date', '');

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

create or replace function public.push_on_report() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and new.html is not distinct from old.html and new.title is not distinct from old.title then
    return null;
  end if;
  insert into public.push_outbox (employee_id, kind, data)
  select a.id, 'report', jsonb_build_object('date', new.report_date, 'title', new.title)
    from public.employees a
   where a.is_admin and a.is_active
     and exists (select 1 from public.push_subscriptions s where s.employee_id = a.id)
  on conflict do nothing;
  if found then perform public.push_kick_once(); end if;
  return null;
end $$;
drop trigger if exists push_report on public.daily_reports;
create trigger push_report after insert or update on public.daily_reports
  for each row execute function public.push_on_report();

-- 5) دوال يستعملها Claude (عبر رابط Supabase) لنشر التقرير وتحديث المشاريع. لا تُستدعى من التطبيق
create or replace function public.publish_daily_report(p_date date, p_title text, p_html text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if p_date is null or p_html is null or length(btrim(p_html)) = 0 then
    raise exception 'publish_daily_report: التاريخ ومحتوى التقرير مطلوبان';
  end if;
  insert into public.daily_reports (report_date, title, html, source)
  values (p_date, left(coalesce(p_title, ''), 200), p_html, 'claude')
  on conflict (report_date) do update set title = excluded.title, html = excluded.html, source = 'claude'
  returning id into v;
  return v;
end $$;

-- يحدّث المشروع باسمه (أو ينشئه)، ويغيّر الحقول المرسلة فقط، ويضيف ملاحظة إن وُجدت
create or replace function public.upsert_project(
  p_name text, p_status text default null, p_progress int default null, p_owner text default null,
  p_due date default null, p_next text default null, p_summary text default null, p_note text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if p_name is null or length(btrim(p_name)) = 0 then raise exception 'upsert_project: اسم المشروع مطلوب'; end if;
  select id into v from public.projects where lower(btrim(name)) = lower(btrim(p_name));
  if v is null then
    insert into public.projects (name, status, progress, owner, due_date, next_step, summary, updated_by)
    values (btrim(p_name), coalesce(p_status, 'active'), coalesce(p_progress, 0), p_owner, p_due, p_next, p_summary, 'claude')
    returning id into v;
  else
    update public.projects set
      status = coalesce(p_status, status), progress = coalesce(p_progress, progress),
      owner = coalesce(p_owner, owner), due_date = coalesce(p_due, due_date),
      next_step = coalesce(p_next, next_step), summary = coalesce(p_summary, summary), updated_by = 'claude'
     where id = v;
  end if;
  if p_note is not null and length(btrim(p_note)) > 0 then
    insert into public.project_updates (project_id, body, source, author) values (v, btrim(p_note), 'claude', 'Claude');
  end if;
  return v;
end $$;
revoke all on function public.publish_daily_report(date, text, text) from public, anon, authenticated;
revoke all on function public.upsert_project(text, text, int, text, date, text, text, text) from public, anon, authenticated;
revoke all on function public.push_on_report() from public, anon, authenticated;
revoke all on function public.touch_updated_at() from public, anon, authenticated;

commit;
notify pgrst, 'reload schema';
