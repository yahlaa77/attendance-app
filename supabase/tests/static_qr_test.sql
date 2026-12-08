-- ============================================================
--  اختبار رمز QR الثابت. شغّله بعد static_qr.sql.
--  كل شيء هنا يحدث داخل معاملة تُلغى في النهاية (raise exception)،
--  فلا تبقى أي بيانات اختبار في قاعدة البيانات. النتائج تظهر في رسالة الخطأ.
-- ============================================================
do $$
declare
  ua    uuid := gen_random_uuid();   -- مدير (يملك صلاحية qr)
  us    uuid := gen_random_uuid();   -- موظف بلا صلاحية
  tok   text;
  bad   text;
  old   text;
  slot  bigint := floor(extract(epoch from now()) / 30)::bigint;
  msg   text;
  rep   text := '';
begin
  insert into auth.users (id, email, aud, role, created_at, updated_at) values
    (ua, 'qr-adm@example.invalid', 'authenticated', 'authenticated', now(), now()),
    (us, 'qr-stf@example.invalid', 'authenticated', 'authenticated', now(), now());

  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (ua, 'اختبار مدير QR', 'qr-adm@example.invalid', true, true);
  insert into public.employees (user_id, full_name, email, is_admin, is_active)
    values (us, 'اختبار موظف QR', 'qr-stf@example.invalid', false, true);

  -- Q1: الشكل ثابت ولا يحمل أي زمن
  tok := public.static_qr_token();
  rep := rep || 'Q1 token_format=' || (tok ~ '^ATT:[0-9a-f]{64}$')::text || E'\n';

  -- Q2: الرمز نفسه بعد مرور الوقت
  perform pg_sleep(1.1);
  rep := rep || 'Q2 same_after_time=' || (public.static_qr_token() = tok)::text || E'\n';

  -- Q3: المدير يقرأ الرمز نفسه من admin_current_qr
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', ua::text, true);
  rep := rep || 'Q3 manager_reads_same=' || (public.admin_current_qr() = tok)::text || E'\n';

  -- Q4: الموظف بلا صلاحية لا يقرأ الرمز
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', us::text, true);
  begin
    perform public.admin_current_qr();
    msg := 'no error';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'Q4 staff_cannot_read=' || (msg like '%ليس لديك صلاحية%')::text || E'\n';

  -- Q5: لا يستطيع دور من أدوار التطبيق استدعاء الدالة الداخلية مباشرة
  rep := rep || 'Q5 no_direct_execute='
              || (not has_function_privilege('authenticated', 'public.static_qr_token()', 'EXECUTE')
                  and not has_function_privilege('anon', 'public.static_qr_token()', 'EXECUTE'))::text || E'\n';

  -- Q6: الرمز القديم المتغير (ATT:<رقم الفترة>:<hmac>) يُرفض
  old := 'ATT:' || slot || ':' || encode(hmac(slot::text, (select qr_key from public.secrets where id = 1), 'sha256'), 'hex');
  begin
    perform public.record_attendance(old, 0, 0, null);
    msg := 'no error';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'Q6 rotating_token_rejected=' || (msg like '%رمز QR غير صالح%')::text || E'\n';

  -- Q7: رمز معدّل بتغيير حرف واحد يُرفض
  bad := left(tok, length(tok) - 1) || case when right(tok, 1) = '0' then '1' else '0' end;
  begin
    perform public.record_attendance(bad, 0, 0, null);
    msg := 'no error';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'Q7 tampered_rejected=' || (msg like '%رمز QR غير صالح%')::text || E'\n';

  -- Q8: الرمز الصحيح يجتاز بوابة QR، فيكون الرفض بسبب المسافة لا بسبب الرمز
  begin
    perform public.record_attendance(tok, 0, 0, null);
    msg := 'no error';
  exception when others then
    msg := sqlerrm;
  end;
  rep := rep || 'Q8 valid_token_passes_gate=' || (msg like '%خارج نطاق الفرع%')::text || E'\n';

  raise exception 'STATIC_QR_TESTS (لم يُحفظ شيء): %', E'\n' || rep;
end $$;
