"""اختبار أدوات المدير في Chrome: تصحيح الحضور وسجل التغييرات والنسخة الاحتياطية،
مع قاعدة بيانات وهمية داخل الصفحة (لا تتصل بأي خادم حقيقي)."""
import json
import mimetypes
import os
import sys
from datetime import datetime, timedelta, timezone

from playwright.sync_api import sync_playwright


def with_history(seed):
    """سجلات الرواتب والدوام بتاريخ سريان قديم، مطابقة للقيم الحالية (كما تفعل التعبئة في effective_dating.sql)"""
    seed['employee_pay_history'] = [{'employee_id': p['employee_id'], 'valid_from': '2020-01-01',
                                     'monthly_salary': p['monthly_salary']} for p in seed.get('employee_pay', [])]
    seed['employee_schedule_history'] = [{'employee_id': e['id'], 'valid_from': '2020-01-01',
                                          'work_start': e.get('work_start', '08:00:00'), 'work_end': e.get('work_end', '20:00:00'),
                                          'work_days': e.get('work_days', [1, 2, 3, 4, 5, 6, 7]),
                                          'grace_minutes': e.get('grace_minutes', 5)} for e in seed.get('employees', [])]
    return seed

APP = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
ORIGIN = 'https://yahlaa77.github.io/attendance-app/'
HERE = os.path.dirname(os.path.abspath(__file__))
FAKE = open(os.path.join(HERE, 'fake_supabase.js'), encoding='utf-8').read()
# مسار Chrome من CHROME_PATH إن وُجد، وإلا متصفح Playwright المدمج
CHROME = {'executable_path': os.environ['CHROME_PATH']} if os.environ.get('CHROME_PATH') else {}
RIYADH = timezone(timedelta(hours=3))
TODAY = datetime.now(RIYADH).date()
BULK_DAYS = 1248   # مع السجلين المزروعين يصبح المجموع 1250، فيتجاوز النسخ الاحتياطي حدّ 1000 سطر للطلب


def day(n):
    return (TODAY - timedelta(days=n)).isoformat()


YEST = day(1)

# يسجل النقرات على الروابط ويلتقط ملف النسخة الاحتياطية قبل أن يلغي الكود رابطه
SPY = r"""
window.__clicks = [];
window.__lastBlob = null;
const __createURL = URL.createObjectURL.bind(URL);
URL.createObjectURL = function (blob) { window.__lastBlob = blob; return __createURL(blob); };
HTMLAnchorElement.prototype.click = function () {
  const href = this.href || '';
  window.__clicks.push({ href: href.startsWith('blob:') ? 'blob' : href, download: this.download || null });
};
"""

AUDIT_SEED = [{
    'id': 1, 'changed_at': f'{day(3)}T07:00:00+00:00', 'actor_id': None, 'table_name': 'employee_pay',
    'row_key': 'e1', 'action': 'update', 'reason': None,
    'old_row': {'employee_id': 'e1', 'monthly_salary': '2800.00', 'updated_at': '2026-11-01T00:00:00+00:00'},
    'new_row': {'employee_id': 'e1', 'monthly_salary': '3000.00', 'updated_at': '2026-12-01T00:00:00+00:00'},
}]

results = []


def check(name, cond, detail=''):
    results.append((name, bool(cond)))
    print(('PASS ' if cond else 'FAIL ') + name + ('' if cond or not detail else '  -> ' + str(detail)))


def emp(eid, name, uid=None, admin=False, active=True):
    return {'id': eid, 'user_id': uid, 'full_name': name, 'email': eid + '@example.com', 'is_admin': admin,
            'is_active': active, 'work_start': '08:00:00', 'work_end': '20:00:00',
            'work_days': [1, 2, 3, 4, 5, 6, 7], 'grace_minutes': 5, 'created_at': '2020-01-01T00:00:00+03:00'}


def attendance_seed():
    rows = [
        {'id': 'a1', 'employee_id': 'e1', 'work_date': YEST, 'check_in_at': f'{YEST}T08:20:00+03:00',
         'check_in_status': 'late', 'check_in_distance_m': 3.5, 'check_out_at': f'{YEST}T20:00:00+03:00',
         'check_out_status': 'on_time', 'check_out_distance_m': 4.1},
        {'id': 'a2', 'employee_id': 'e2', 'work_date': YEST, 'check_in_at': f'{YEST}T08:00:00+03:00',
         'check_in_status': 'on_time', 'check_in_distance_m': 2.0, 'check_out_at': f'{YEST}T19:00:00+03:00',
         'check_out_status': 'early', 'check_out_distance_m': 2.2},
    ]
    for n in range(2, 2 + BULK_DAYS):
        d = day(n)
        rows.append({'id': f'b{n:05d}', 'employee_id': 'e2', 'work_date': d, 'check_in_at': f'{d}T08:00:00+03:00',
                     'check_in_status': 'on_time', 'check_in_distance_m': None,
                     'check_out_at': f'{d}T20:00:00+03:00', 'check_out_status': 'on_time',
                     'check_out_distance_m': None})
    return rows


def make_seed():
    return {
        'employees': [emp('adm', 'المدير', uid='u-admin', admin=True), emp('e1', 'صهيب عمر', uid='u-e1'),
                      emp('e2', 'سارة'), emp('e3', 'خالد', active=False)],
        'attendance': attendance_seed(),
        'leave_requests': [],
        'employee_pay': [{'employee_id': 'e1', 'monthly_salary': '3000.00'},
                         {'employee_id': 'e2', 'monthly_salary': '2400.00'}],
        'payroll_adjustments': [],
        'audit_log': json.loads(json.dumps(AUDIT_SEED)),
        'settings': [{'id': 1, 'office_name': 'DARB | Coffee', 'office_lat': 20.476423, 'office_lng': 45.579114,
                      'radius_m': 15, 'max_accuracy_m': 100, 'manager_email': 'darbcoffee.su@gmail.com'}],
        '__me': 'u-admin',
    }


def handle_route(route):
    url = route.request.url
    if url.startswith('https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2'):
        return route.fulfill(status=200, content_type='application/javascript', body=FAKE)
    if 'html5-qrcode' in url:
        return route.fulfill(status=200, content_type='application/javascript',
                             body='window.Html5Qrcode = function () {};')
    if 'qrcode@1.5.3' in url:
        return route.fulfill(status=200, content_type='application/javascript',
                             body='export default { toCanvas(c, t, o, cb) { if (typeof cb === "function") cb(null); '
                                  'return Promise.resolve(); } };')
    if url.startswith(ORIGIN):
        rel = url[len(ORIGIN):].split('?')[0].split('#')[0] or 'index.html'
        path = os.path.join(APP, rel)
        if os.path.isfile(path):
            ctype = mimetypes.guess_type(path)[0] or 'application/octet-stream'
            with open(path, 'rb') as f:
                return route.fulfill(status=200, content_type=ctype, body=f.read())
        return route.fulfill(status=404, body='not found')
    return route.abort()


def wait_visible(page, selector, timeout=20000):
    page.wait_for_selector(selector, state='visible', timeout=timeout)


def wait_text(page, needle, timeout=10000):
    try:
        page.wait_for_function("(s) => document.getElementById('msg').textContent.includes(s)", arg=needle,
                               timeout=timeout)
        return True
    except Exception:
        return False


def att(page, rid):
    return page.evaluate("(id) => { const r = window.__DB.attendance.find(x => x.id === id); "
                         "return r ? { ...r } : null; }", rid)


def pick_day(page, d):
    page.fill('#todayPick', d)
    page.dispatch_event('#todayPick', 'change')
    page.wait_for_function("(d) => typeof todayState !== 'undefined' && todayState.day === d && "
                           "document.querySelectorAll('#todayBody tr').length > 0", arg=d, timeout=10000)


def s_admin(page):
    page.goto(ORIGIN + '?lang=ar')
    wait_visible(page, '#adminView')
    page.click(".tabs button[data-tab='today']")
    page.wait_for_function("() => typeof todayState !== 'undefined' && todayState.day !== '' && "
                           "document.querySelectorAll('#todayBody tr').length > 0", timeout=15000)
    check('date picker cannot go past today', page.get_attribute('#todayPick', 'max') == TODAY.isoformat(),
          page.get_attribute('#todayPick', 'max'))
    check('today table has six columns',
          page.evaluate("() => document.querySelector(\"[data-pane='today'] thead\").querySelectorAll('th').length") == 6)
    check('inactive employee without a record is not listed', 'خالد' not in page.inner_text('#todayBody'))

    pick_day(page, YEST)
    check('yesterday lists both recorded employees',
          page.locator('#todayBody tr', has_text='صهيب عمر').count() == 1
          and page.locator('#todayBody tr', has_text='سارة').count() == 1)
    check('no corrected badge before any correction', page.locator('#todayBody .badge.gray').count() == 0)

    # 1) نموذج التصحيح يُعبَّأ بالوقت المحلي للرياض
    page.click("#todayBody .js-edit-att[data-emp='e1']")
    wait_visible(page, '#attEdit')
    check('card title names the employee', 'صهيب عمر' in page.inner_text('#attEditTitle'),
          page.inner_text('#attEditTitle'))
    check('check-in is prefilled in Riyadh time', page.input_value('#attIn') == f'{YEST}T08:20',
          page.input_value('#attIn'))
    check('check-out is prefilled in Riyadh time', page.input_value('#attOut') == f'{YEST}T20:00',
          page.input_value('#attOut'))

    # 2) السبب إلزامي
    page.fill('#attIn', f'{YEST}T08:02')
    page.click('#attSave')
    check('a missing reason is refused', wait_text(page, 'اكتب سبب التعديل'), page.inner_text('#msg'))
    check('a refused save leaves the record unchanged', att(page, 'a1')['check_in_at'] == f'{YEST}T08:20:00+03:00')

    # 3) الانصراف قبل الحضور
    page.fill('#attReason', 'تصحيح وقت الحضور')
    page.fill('#attOut', f'{YEST}T07:00')
    page.click('#attSave')
    check('check-out before check-in is refused', wait_text(page, 'وقت الانصراف يجب أن يكون بعد'),
          page.inner_text('#msg'))

    # 4) الحضور في تاريخ غير تاريخ السجل
    page.fill('#attIn', f'{day(2)}T08:00')
    page.fill('#attOut', '')
    page.click('#attSave')
    check('check-in on another date is refused', wait_text(page, 'يقع في تاريخ السجل'), page.inner_text('#msg'))

    # 5) زر الإلغاء يغلق النموذج دون حفظ
    page.click('#attCancel')
    check('cancel closes the card', page.locator('#attEdit').is_hidden())
    check('cancel saves nothing', att(page, 'a1')['check_in_at'] == f'{YEST}T08:20:00+03:00')

    # 6) تصحيح صحيح
    page.click("#todayBody .js-edit-att[data-emp='e1']")
    wait_visible(page, '#attEdit')
    page.fill('#attIn', f'{YEST}T08:02')
    page.fill('#attOut', f'{YEST}T20:00')
    page.fill('#attReason', 'تصحيح وقت الحضور')
    page.click('#attSave')
    check('valid correction is saved', wait_text(page, 'تم حفظ التصحيح'), page.inner_text('#msg'))
    rec = att(page, 'a1')
    check('stored check-in is the corrected Riyadh time', rec['check_in_at'] == f'{YEST}T08:02:00+03:00', rec)
    check('stored status is recomputed to on time', rec['check_in_status'] == 'on_time', rec)
    check('stored reason and the manager id are recorded',
          rec['correction_reason'] == 'تصحيح وقت الحضور' and rec['corrected_by'] == 'adm', rec)
    check('card closes after saving', page.locator('#attEdit').is_hidden())
    page.wait_for_function("() => document.querySelectorAll('#todayBody .badge.gray').length === 1", timeout=10000)
    check('the list marks the corrected row', page.locator('#todayBody .badge.gray').count() == 1)

    # 7) الحذف: يتطلب سبباً ثم تأكيداً
    page.click("#todayBody .js-edit-att[data-emp='e2']")
    wait_visible(page, '#attEdit')
    page.click('#attDelete')
    check('delete without a reason is refused', wait_text(page, 'اكتب سبب التعديل'), page.inner_text('#msg'))
    page.fill('#attReason', 'إدخال مكرر')
    page.click('#attDelete')
    check('delete reports success', wait_text(page, 'تم حذف سجل اليوم'), page.inner_text('#msg'))
    check('the record is gone from the database', att(page, 'a2') is None)

    # 8) حذف يوم بلا سجل
    page.click("#todayBody .js-edit-att[data-emp='e2']")
    wait_visible(page, '#attEdit')
    page.fill('#attReason', 'محاولة حذف')
    page.click('#attDelete')
    check('deleting a day with no record is refused', wait_text(page, 'لا يوجد سجل حضور'), page.inner_text('#msg'))

    # 9) الموظف العادي لا يستطيع تنفيذ التصحيح في قاعدة البيانات
    page.evaluate("() => { window.__DB.__me = 'u-e1'; }")
    err = page.evaluate("async (d) => { const r = await sb.rpc('admin_set_attendance', { p_employee_id: 'e2', "
                        "p_work_date: d, p_check_in: null, p_check_out: null, p_reason: 'تجربة' }); "
                        "return r.error ? r.error.message : ''; }", YEST)
    page.evaluate("() => { window.__DB.__me = 'u-admin'; }")
    check('a non-manager cannot run the correction', 'ليس لديك صلاحية' in err, err)

    # 10) سجل التغييرات
    page.click(".tabs button[data-tab='audit']")
    wait_visible(page, "[data-pane='audit']")
    page.wait_for_function("() => document.querySelectorAll('#auditBody tr').length >= 3", timeout=10000)
    audit = page.inner_text('#auditBody')
    check('audit shows the correction reason and the manager as actor',
          'تصحيح وقت الحضور' in audit and 'المدير' in audit, audit[:300])
    check('audit shows the check-in change as old and new time', 'وقت الحضور' in audit and '→' in audit)
    check('audit shows the deletion with its reason and employee', 'إدخال مكرر' in audit and 'سارة' in audit)
    check('audit shows the action labels', 'تعديل' in audit and 'حذف' in audit)
    check('audit labels a change without an account as system', 'النظام' in audit)
    check('audit shows the salary old and new values',
          'الراتب الشهري' in audit and '2800.00 → 3000.00' in audit)
    check('audit hides technical columns', 'updated_at' not in audit and 'corrected_at' not in audit)

    # 11) النسخة الاحتياطية: الصفحات كلها، بلا مفاتيح QR
    page.evaluate("() => { window.__lastBlob = null; window.__clicks = []; }")
    page.click(".tabs button[data-tab='settings']")
    wait_visible(page, '#backupBtn')
    expected_att = page.evaluate("() => window.__DB.attendance.length")
    expected_audit = page.evaluate("() => window.__DB.audit_log.length")
    page.click('#backupBtn')
    page.wait_for_function("() => window.__lastBlob !== null", timeout=30000)
    payload = json.loads(page.evaluate("async () => await window.__lastBlob.text()"))
    tables = payload.get('tables', {})
    downloads = [c.get('download') for c in page.evaluate("() => window.__clicks") if c.get('download')]
    check('backup is named with the Riyadh date', downloads[-1:] == [f'darb-backup-{TODAY.isoformat()}.json'],
          downloads)
    check('backup holds the business tables and the change log, never secrets',
          set(tables) == {'employees', 'employee_pay', 'attendance', 'leave_requests', 'payroll_adjustments',
                          'settings', 'audit_log', 'employee_pay_history', 'employee_schedule_history',
                          'daily_tasks'}, sorted(tables))
    check('backup pages past the 1000-row limit without losing rows',
          len(tables.get('attendance', [])) == expected_att and expected_att > 1000,
          (len(tables.get('attendance', [])), expected_att))
    check('backup includes all employees and the full change log',
          len(tables.get('employees', [])) == 4 and len(tables.get('audit_log', [])) == expected_audit,
          (len(tables.get('employees', [])), len(tables.get('audit_log', []))))
    check('backup row ids are unique',
          len({r['id'] for r in tables.get('attendance', [])}) == len(tables.get('attendance', [])))

    # 12) الإنجليزية: العناوين مترجمة بلا مفاتيح ظاهرة
    page.click(".lang[data-lang='en']")
    page.wait_for_function("() => document.documentElement.lang === 'en'", timeout=10000)
    check('English tab label reads Change log',
          page.inner_text(".tabs button[data-tab='audit']").strip() == 'Change log')
    page.click(".tabs button[data-tab='audit']")
    wait_visible(page, "[data-pane='audit']")
    page.wait_for_function("() => document.querySelectorAll('#auditBody tr').length >= 3", timeout=10000)
    headers = page.evaluate("() => [...document.querySelector(\"[data-pane='audit'] thead\")"
                            ".querySelectorAll('th')].map(th => th.textContent.trim())")
    check('English audit headers are translated', 'Reason' in headers and 'Action' in headers, headers)
    en_text = page.inner_text("[data-pane='audit']")
    check('English audit pane has no leftover keys or braces',
          'audit_' not in en_text and 'auditTbl_' not in en_text and '{' not in en_text and '}' not in en_text)
    page.click(".lang[data-lang='ar']")
    page.wait_for_timeout(300)


def run(scenario):
    errors = []
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True, **CHROME, args=['--no-sandbox'])
        try:
            ctx = browser.new_context(service_workers='block', viewport={'width': 1280, 'height': 900})
            ctx.route('**/*', handle_route)
            ctx.add_init_script('window.__DB = ' + json.dumps(with_history(make_seed()), ensure_ascii=False) + ';\n' + SPY)
            page = ctx.new_page()
            page.on('pageerror', lambda e: errors.append('pageerror: ' + str(e)))

            def on_console(m):
                if m.type == 'error' and 'Failed to load resource' not in m.text:
                    errors.append('console: ' + m.text)

            page.on('console', on_console)
            page.on('dialog', lambda d: d.accept())
            try:
                scenario(page)
            except Exception as e:  # a timed-out wait means the screen never reached the expected state
                check(f'{scenario.__name__} reached its expected screens', False, repr(e)[:300])
        finally:
            browser.close()
    return errors


def main():
    errors = run(s_admin)
    check('no page or console errors', not errors, errors)
    failed = [n for n, ok in results if not ok]
    print(f'\n{len(results) - len(failed)}/{len(results)} browser checks passed')
    if failed:
        print('FAILED:', failed)
        sys.exit(1)


if __name__ == '__main__':
    main()
