# الاختبارات

## اختبارات الواجهة

- `node tests/check.js`: فحص محلي بلا متصفح. يتحقق من صياغة السكربت واكتمال الترجمات الأربع ومن منطق حساب الرواتب (الحالات من A إلى M3).
- اختبارات المتصفح تشغّل `index.html` مع قاعدة بيانات وهمية داخل الصفحة (`fake_supabase.js`)، ولا تتصل بأي خادم:
  - `python3 tests/dom_test.py`: الرواتب والمكافآت والخصومات والتقارير والتصدير.
  - `python3 tests/dom_effective_test.py`: تغييرات الرواتب والدوام بتاريخ السريان.
  - `python3 tests/dom_admin_test.py`: الإدارة وسجل التغييرات والنسخ الاحتياطي.
  - `python3 tests/dom_store_test.py`: ملفات التثبيت كتطبيق (manifest وService Worker والأيقونات).
- المتطلبات: `pip install playwright` ومتصفح Chrome. إن لم يكن Chrome في مساره الافتراضي فعيّن `CHROME_PATH=/path/to/chrome`، أو ثبّت متصفح Playwright المدمج بالأمر `playwright install chromium`.

## اختبارات قاعدة البيانات (SQL)

- يلزم خادم PostgreSQL 16 يعمل محلياً على المقبس `/tmp` والمنفذ 5433 (أو عيّن `PGHOST` و`PGPORT`).
- `supabase/tests/run_local.sh` يبني قاعدة اختبار من ملفات `supabase/` بالترتيب نفسه المطبّق على Supabase، ثم يشغّل كل `*_test.sql`. يخرج برمز فشل عند وجود فحص بالقيمة `false` أو عند عدم اكتمال اختبار.
- السكربت يحذف قاعدة الاختبار (`ATTN_TEST_DB`، الافتراضي `attn`) ثم يعيد إنشاءها، ولذلك يرفض أي مضيف بعيد. لا تشغّله على قاعدة الإنتاج.
- عند إضافة ملف مخطط جديد، أضفه إلى قائمة `MIGRATIONS` في السكربت.
