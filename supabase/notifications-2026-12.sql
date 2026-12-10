-- =====================================================================
-- إشعارات التطبيق (ديسمبر 2026)
-- يُشغَّل بعد update-2026-12.sql، ويمكن تشغيله أكثر من مرة دون ضرر.
--
-- ما يُرسَل:
--   - تعميم أو توجيه جديد: لكل مستلم.
--   - مهمة جديدة: للموظف الذي وُزعت عليه (إشعار واحد مهما كان عدد الأيام).
--   - تذكير بالحضور: بعد بداية الدوام بخمس دقائق لمن لم يسجّل حضوره،
--     إلا في أيام الراحة والإجازات المعتمدة.
-- كيف يعمل:
--   كل إشعار يُكتب في جدول push_outbox، ثم تُستدعى دالة الخادم push (Edge Function)
--   عبر pg_net فتشفّره وترسله إلى أجهزة الموظف المسجلة في push_subscriptions.
--   مهمة مجدولة (pg_cron) كل 5 دقائق ترسل التذكيرات وتعيد محاولة ما تعثّر.
-- =====================================================================

-- الامتدادات (متاحة في Supabase)
do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_net') then
    create extension if not exists pg_net with schema extensions;
  end if;
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron with schema pg_catalog;
  end if;
end $$;

begin;

-- ---------- الجداول ----------
-- مفاتيح VAPID: تولّدها دالة الخادم مرة واحدة، ولا يقرأ المفتاح الخاص أحد غيرها
create table if not exists public.push_keys (
  id          int primary key default 1 check (id = 1),
  public_key  text not null,
  private_jwk jsonb not null,
  created_at  timestamptz not null default now()
);

-- أجهزة الموظفين المفعّل عليها الإشعارات (الجهاز يتبع آخر من سجّل الدخول عليه)
create table if not exists public.push_subscriptions (
  id              uuid primary key default gen_random_uuid(),
  employee_id     uuid not null references public.employees(id) on delete cascade,
  endpoint        text not null unique check (char_length(endpoint) <= 1000),
  p256dh          text not null,
  auth            text not null,
  lang            text not null default 'ar' check (lang in ('ar', 'en', 'bn', 'hi')),
  created_at      timestamptz not null default now(),
  last_success_at timestamptz,
  failures        int not null default 0
);
create index if not exists push_subscriptions_employee_idx on public.push_subscriptions (employee_id);

-- الإشعارات المنتظرة والمرسلة (تُحذف بعد 30 يوماً)
create table if not exists public.push_outbox (
  id          bigint generated always as identity primary key,
  employee_id uuid not null references public.employees(id) on delete cascade,
  kind        text not null check (kind in ('notice', 'task', 'reminder', 'test')),
  data        jsonb not null default '{}',
  tx          bigint not null default txid_current(),
  created_at  timestamptz not null default now(),
  claimed_at  timestamptz,
  attempts    int not null default 0,
  sent_at     timestamptz,
  unique (employee_id, kind, tx)          -- إشعار واحد لكل موظف لكل نوع في العملية الواحدة
);
create index if not exists push_outbox_pending_idx on public.push_outbox (id) where sent_at is null;
create index if not exists push_outbox_reminder_idx on public.push_outbox (employee_id, (data->>'date')) where kind = 'reminder';

alter table public.push_keys enable row level security;
alter table public.push_subscriptions enable row level security;
alter table public.push_outbox enable row level security;
revoke all on public.push_keys, public.push_subscriptions, public.push_outbox from anon, authenticated;

-- ---------- استدعاء دالة الخادم ----------
create or replace function public.push_kick() returns void
language plpgsql security definer set search_path = public as $$
begin
  if to_regnamespace('net') is null then return; end if;
  perform net.http_post(
    url := 'https://bngsmtmngpgccvdwiuvb.supabase.co/functions/v1/push',
    body := '{}'::jsonb,
    headers := '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds := 30000);
end $$;

-- مرة واحدة في كل عملية، وتنفَّذ بعد حفظها
create or replace function public.push_kick_once() returns void
language plpgsql security definer set search_path = public as $$
begin
  if current_setting('push.kicked', true) = '1' then return; end if;
  perform set_config('push.kicked', '1', true);
  perform public.push_kick();
end $$;

-- ---------- إنشاء الإشعارات ----------
create or replace function public.push_on_notice_recipient() returns trigger
language plpgsql security definer set search_path = public as $$
declare n public.notices%rowtype;
begin
  if not exists (select 1 from public.push_subscriptions s where s.employee_id = new.employee_id) then
    return null;
  end if;
  select * into n from public.notices where id = new.notice_id;
  if not found or n.archived_at is not null then return null; end if;
  insert into public.push_outbox (employee_id, kind, data)
  values (new.employee_id, 'notice',
          jsonb_build_object('notice_id', n.id, 'kind', n.kind, 'title', n.title, 'important', n.important))
  on conflict (employee_id, kind, tx) do update set data = excluded.data;
  perform public.push_kick_once();
  return null;
end $$;
drop trigger if exists push_notice_recipient on public.notice_recipients;
create trigger push_notice_recipient after insert on public.notice_recipients
  for each row execute function public.push_on_notice_recipient();

create or replace function public.push_on_task() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.employee_id is not distinct from new.created_by then return null; end if;
  if not exists (select 1 from public.push_subscriptions s where s.employee_id = new.employee_id) then
    return null;
  end if;
  insert into public.push_outbox (employee_id, kind, data)
  values (new.employee_id, 'task',
          jsonb_build_object('title', new.title, 'from', new.work_date, 'to', new.work_date,
                             'due', to_char(new.due_time, 'HH24:MI'), 'count', 1, 'multi', false))
  on conflict (employee_id, kind, tx) do update set data = push_outbox.data || jsonb_build_object(
    'from',  least((push_outbox.data->>'from')::date, (excluded.data->>'from')::date),
    'to',    greatest((push_outbox.data->>'to')::date, (excluded.data->>'to')::date),
    'count', (push_outbox.data->>'count')::int + 1,
    'multi', (push_outbox.data->>'multi')::boolean
             or push_outbox.data->>'title' is distinct from excluded.data->>'title');
  perform public.push_kick_once();
  return null;
end $$;
drop trigger if exists push_task on public.daily_tasks;
create trigger push_task after insert on public.daily_tasks
  for each row execute function public.push_on_task();

-- إيقاف الموظف أو حذف حسابه يحذف أجهزته
create or replace function public.push_cleanup_employee() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not new.is_active or new.user_id is null then
    delete from public.push_subscriptions where employee_id = new.id;
  end if;
  return null;
end $$;
drop trigger if exists push_cleanup_employee on public.employees;
create trigger push_cleanup_employee after update of is_active, user_id on public.employees
  for each row execute function public.push_cleanup_employee();

-- ---------- نص الإشعار بلغة الجهاز ----------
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

-- ---------- التذكير بالحضور (كل 5 دقائق من pg_cron) ----------
create or replace function public.push_cron(p_now timestamptz default now()) returns integer
language plpgsql security definer set search_path = public as $$
declare
  v_local timestamp := p_now at time zone 'Asia/Riyadh';
  v_today date := (p_now at time zone 'Asia/Riyadh')::date;
  v_dow int := extract(isodow from (p_now at time zone 'Asia/Riyadh'))::int;
  v_count int;
begin
  insert into public.push_outbox (employee_id, kind, data)
  select e.id, 'reminder', jsonb_build_object('date', v_today, 'start', to_char(x.start_at, 'HH24:MI'))
  from public.employees e
  cross join lateral (
    select coalesce(s.work_start, e.work_start) as start_at, coalesce(s.work_days, e.work_days) as days
    from (select (public.schedule_on(e.id, v_today)).*) s
  ) x
  where e.is_active
    and exists (select 1 from public.push_subscriptions p where p.employee_id = e.id)
    and v_dow = any (x.days)
    and v_local >= v_today + x.start_at + interval '5 minutes'
    and v_local <  v_today + x.start_at + interval '60 minutes'
    -- المدير لا يُذكَّر إلا إذا كان يسجّل حضوره فعلاً
    and (not e.is_admin or exists (select 1 from public.attendance a
                                   where a.employee_id = e.id and a.work_date >= v_today - 30))
    and not exists (select 1 from public.attendance a where a.employee_id = e.id and a.work_date = v_today)
    and not exists (select 1 from public.leave_requests l
                    where l.employee_id = e.id and l.status = 'approved' and v_today between l.start_date and l.end_date)
    and not exists (select 1 from public.push_outbox o
                    where o.employee_id = e.id and o.kind = 'reminder' and o.data->>'date' = v_today::text)
  on conflict do nothing;
  get diagnostics v_count = row_count;

  -- تنظيف: أجهزة الموقوفين والمحذوفين، والإشعارات الأقدم من 30 يوماً
  delete from public.push_subscriptions s
   where not exists (select 1 from public.employees e where e.id = s.employee_id and e.is_active and e.user_id is not null);
  delete from public.push_outbox where created_at < p_now - interval '30 days';

  if exists (select 1 from public.push_outbox where sent_at is null and attempts < 5 and created_at > p_now - interval '1 day') then
    perform public.push_kick_once();
  end if;
  return v_count;
end $$;

-- ---------- دوال دالة الخادم (service_role فقط) ----------
create or replace function public.push_get_keys() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('public_key', public_key, 'private_jwk', private_jwk) from public.push_keys where id = 1
$$;

-- أول توليد فقط؛ إن وُجدت مفاتيح تبقى كما هي وتُعاد
create or replace function public.push_set_keys(p_public text, p_private jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  insert into public.push_keys (id, public_key, private_jwk) values (1, p_public, p_private)
  on conflict (id) do nothing;
  return public.push_get_keys();
end $$;

-- يحجز دفعة من الإشعارات المنتظرة، ويعيد سطراً لكل جهاز بنص الإشعار بلغته
create or replace function public.push_claim(p_limit int default 50)
returns table (message_id bigint, subscription_id uuid, endpoint text, p256dh text, auth text, payload text, ttl int)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
begin
  -- ما لا جهاز له، أو لموظف موقوف، يُغلق دون إرسال
  update public.push_outbox o set sent_at = now()
   where o.sent_at is null
     and (not exists (select 1 from public.push_subscriptions s where s.employee_id = o.employee_id)
          or not exists (select 1 from public.employees e where e.id = o.employee_id and e.is_active));

  return query
  with picked as (
    select o.id from public.push_outbox o
    where o.sent_at is null and o.attempts < 5
      and o.created_at > now() - case o.kind when 'reminder' then interval '1 hour'
                                             when 'test' then interval '10 minutes'
                                             else interval '1 day' end
      and (o.claimed_at is null or o.claimed_at < now() - interval '2 minutes')
    order by o.id
    limit greatest(1, least(coalesce(p_limit, 50), 200))
    for update skip locked
  ), upd as (
    update public.push_outbox o
       set claimed_at = now(), attempts = o.attempts + 1
      from picked where o.id = picked.id
    returning o.id, o.employee_id, o.kind, o.data
  )
  select u.id, s.id, s.endpoint, s.p256dh, s.auth, r.j::text, (r.j->>'ttl')::int
  from upd u
  join public.push_subscriptions s on s.employee_id = u.employee_id
  cross join lateral (select public.push_render(u.kind, u.data, s.lang) as j) r
  order by u.id;
end $$;

-- نتيجة الإرسال: [{ "m": رقم الإشعار, "s": رقم الجهاز, "st": رمز HTTP أو 0 }]
create or replace function public.push_done(p_results jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.push_subscriptions s set last_success_at = now(), failures = 0
    from jsonb_to_recordset(p_results) r(m bigint, s uuid, st int)
   where r.s = s.id and r.st between 200 and 299;
  -- 404/410: الجهاز ألغى الاشتراك أو حُذف التطبيق
  delete from public.push_subscriptions s
   using jsonb_to_recordset(p_results) r(m bigint, s uuid, st int)
   where r.s = s.id and r.st in (404, 410);
  update public.push_subscriptions s set failures = s.failures + 1
    from jsonb_to_recordset(p_results) r(m bigint, s uuid, st int)
   where r.s = s.id and not (r.st between 200 and 299) and r.st not in (404, 410);
  delete from public.push_subscriptions where failures >= 20;
  -- يُعد مرسلاً إذا وصل لجهاز واحد على الأقل، أو لم يبق خطأ مؤقت يستحق الإعادة
  update public.push_outbox o set sent_at = now()
   where o.id in (
     select r.m from jsonb_to_recordset(p_results) r(m bigint, s uuid, st int)
     group by r.m
     having bool_or(r.st between 200 and 299)
         or not bool_or(r.st = 0 or r.st = 429 or r.st >= 500));
end $$;

-- ---------- دوال التطبيق (للمستخدمين المسجّلين) ----------
create or replace function public.push_public_key() returns text
language sql stable security definer set search_path = public as $$
  select public_key from public.push_keys where id = 1
$$;

create or replace function public.push_subscribe(p_endpoint text, p_p256dh text, p_auth text, p_lang text default 'ar')
returns void language plpgsql security definer set search_path = public as $$
declare v_me uuid := public.current_employee_id();
begin
  if v_me is null then raise exception 'حسابك غير مرتبط بموظف نشط.'; end if;
  if p_endpoint is null or char_length(p_endpoint) > 1000
     or p_endpoint !~ '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*notify\.windows\.com)/' then
    raise exception 'خدمة الإشعارات في هذا المتصفح غير مدعومة.';
  end if;
  if coalesce(p_p256dh, '') !~ '^[A-Za-z0-9_-]{86,88}=*$' or coalesce(p_auth, '') !~ '^[A-Za-z0-9_-]{22,24}=*$' then
    raise exception 'بيانات الاشتراك في الإشعارات غير صالحة.';
  end if;
  insert into public.push_subscriptions (employee_id, endpoint, p256dh, auth, lang)
  values (v_me, p_endpoint, rtrim(p_p256dh, '='), rtrim(p_auth, '='),
          case when p_lang in ('ar', 'en', 'bn', 'hi') then p_lang else 'ar' end)
  on conflict (endpoint) do update set
    employee_id = excluded.employee_id, p256dh = excluded.p256dh, auth = excluded.auth,
    lang = excluded.lang, failures = 0;
  -- يكفي 5 أجهزة لكل موظف: يبقى الأحدث
  delete from public.push_subscriptions
   where employee_id = v_me
     and id not in (select id from public.push_subscriptions where employee_id = v_me
                    order by created_at desc limit 5);
end $$;

create or replace function public.push_unsubscribe(p_endpoint text) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.push_subscriptions
   where endpoint = p_endpoint and employee_id = public.current_employee_id();
end $$;

create or replace function public.push_test() returns void
language plpgsql security definer set search_path = public as $$
declare v_me uuid := public.current_employee_id();
begin
  if v_me is null then raise exception 'حسابك غير مرتبط بموظف نشط.'; end if;
  if not exists (select 1 from public.push_subscriptions where employee_id = v_me) then
    raise exception 'فعّل الإشعارات على هذا الجهاز أولاً.';
  end if;
  if exists (select 1 from public.push_outbox where employee_id = v_me and kind = 'test'
             and created_at > now() - interval '20 seconds') then
    raise exception 'انتظر قليلاً ثم جرّب مرة أخرى.';
  end if;
  insert into public.push_outbox (employee_id, kind) values (v_me, 'test');
  perform public.push_kick_once();
end $$;

-- ---------- الصلاحيات على الدوال ----------
do $$
declare f text;
begin
  foreach f in array array[
    'public.push_public_key()', 'public.push_subscribe(text, text, text, text)',
    'public.push_unsubscribe(text)', 'public.push_test()'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  foreach f in array array[
    'public.push_get_keys()', 'public.push_set_keys(text, jsonb)',
    'public.push_claim(int)', 'public.push_done(jsonb)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    if exists (select 1 from pg_roles where rolname = 'service_role') then
      execute format('grant execute on function %s to service_role', f);
    end if;
  end loop;
  foreach f in array array[
    'public.push_kick()', 'public.push_kick_once()', 'public.push_on_notice_recipient()', 'public.push_on_task()',
    'public.push_cleanup_employee()', 'public.push_render(text, jsonb, text, date)', 'public.push_cron(timestamptz)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;

-- ---------- الجدولة: كل 5 دقائق ----------
do $$
begin
  if to_regnamespace('cron') is not null then
    perform cron.unschedule(jobid) from cron.job where jobname = 'darb-push';
    perform cron.schedule('darb-push', '*/5 * * * *', 'select public.push_cron()');
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
