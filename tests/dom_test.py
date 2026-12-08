"""اختبار واجهة الرواتب في متصفح حقيقي (Chrome) مع قاعدة بيانات وهمية داخل الصفحة.
يخدم index.html من القرص كأنه صفحة GitHub Pages، ويعترض طلبات Supabase والمكتبات الخارجية.
"""
import calendar
import json
import mimetypes
import os
import sys
import urllib.parse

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

# يسجل النقرات على الروابط (تنزيل CSV والبريد) ويلتقط ملف CSV قبل أن يلغي الكود رابطه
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

ROW_JS = r"""(name) => {
  const rows = [...document.querySelectorAll('#payBody tr')];
  const r = rows.find(tr => (tr.querySelector('td')?.textContent || '').includes(name));
  if (!r) return null;
  return [...r.querySelectorAll('td')].map(td => td.innerText.replace(/[‎‏؜]/g, '').trim());
}"""

FMT_JS = r"n => fmtMoney(n).replace(/[‎‏؜]/g, '').trim()"

HEADERS_JS = r"""(sel) => [...document.querySelector(sel).querySelector('table').querySelectorAll('thead th')]
  .map(th => th.textContent.trim())"""

results = []


def check(name, cond, detail=''):
    results.append((name, bool(cond)))
    print(('PASS ' if cond else 'FAIL ') + name + ('' if cond or not detail else '  -> ' + str(detail)))


def month_days(ym):
    y, m = map(int, ym.split('-'))
    return [f'{y:04d}-{m:02d}-{d:02d}' for d in range(1, calendar.monthrange(y, m)[1] + 1)]


DAYS = month_days('2026-12')


def emp(eid, name, uid=None, admin=False, active=True):
    return {'id': eid, 'user_id': uid, 'full_name': name, 'email': eid + '@example.com',
            'is_admin': admin, 'is_active': active, 'work_start': '08:00:00', 'work_end': '20:00:00',
            'work_days': [1, 2, 3, 4, 5, 6, 7], 'grace_minutes': 5, 'created_at': '2026-01-01T00:00:00+03:00'}


def full_attendance(eid):
    return [{'employee_id': eid, 'work_date': d, 'check_in_at': f'{d}T08:00:00+03:00',
             'check_out_at': f'{d}T20:00:00+03:00'} for d in DAYS]


SEED = {
    'employees': [emp('adm', 'المدير', uid='u-admin', admin=True), emp('e1', 'صهيب عمر', uid='u-e1'),
                  emp('e2', 'سارة'), emp('e3', 'خالد', active=False)],
    'attendance': full_attendance('e1') + full_attendance('e2'),
    'leave_requests': [],
    'employee_pay': [{'employee_id': 'adm', 'monthly_salary': '0.00'},
                     {'employee_id': 'e1', 'monthly_salary': '3000.00'},
                     {'employee_id': 'e2', 'monthly_salary': '2400.00'},
                     {'employee_id': 'e3', 'monthly_salary': '1500.00'}],
    'payroll_adjustments': [{'id': 'nov1', 'employee_id': 'e1', 'period': '2026-11', 'kind': 'bonus',
                             'amount': '500.00', 'note': 'شهر سابق', 'created_at': '2026-11-30T10:00:00Z'}],
    'settings': [{'id': 1, 'manager_email': 'darbcoffee.su@gmail.com'}],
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


def main():
    errors, noise = [], []
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True, **CHROME,
                                    args=['--no-sandbox'])
        ctx = browser.new_context(service_workers='block', viewport={'width': 1280, 'height': 900})
        ctx.route('**/*', handle_route)
        ctx.add_init_script('window.__DB = ' + json.dumps(with_history(SEED), ensure_ascii=False) + ';\n' + SPY)
        page = ctx.new_page()
        page.on('pageerror', lambda e: errors.append('pageerror: ' + str(e)))

        def on_console(m):
            if m.type == 'error':
                (noise if 'Failed to load resource' in m.text else errors).append('console: ' + m.text)

        page.on('console', on_console)
        page.on('dialog', lambda d: d.accept())

        page.goto(ORIGIN + '?lang=ar')
        page.wait_for_selector('#adminView:not(.hidden)', timeout=20000)
        page.evaluate("() => { document.getElementById('payMonth').value = '2026-12'; }")
        page.click(".tabs button[data-tab='payroll']")
        page.wait_for_function("() => document.querySelectorAll('#payBody tr').length >= 4", timeout=15000)

        def cells(name):
            return page.evaluate(ROW_JS, name)

        def fm(n):
            return page.evaluate(FMT_JS, n)

        def db_adj():
            return page.evaluate("() => window.__DB.payroll_adjustments.map(a => ({...a}))")

        # 1) الجدول: 15 عموداً، والصافي الابتدائي = الراتب (لا حضور ناقص ولا تأخير)
        width = page.evaluate("() => document.querySelector(\"[data-pane='payroll'] table\").querySelectorAll('thead th').length")
        check('payroll table has 15 columns', width == 15, width)
        e1, e2, e3 = cells('صهيب عمر'), cells('سارة'), cells('خالد')
        check('row cells count is 15', e1 and len(e1) == 15, e1)
        check('initial net of e1 equals salary 3000', e1[14] == fm(3000), (e1[14], fm(3000)))
        check('initial net of e2 equals salary 2400', e2[14] == fm(2400), (e2[14], fm(2400)))
        check('inactive e3 keeps full salary (no absence charge)', e3[14] == fm(1500), (e3[14], fm(1500)))

        # 2) إضافة مكافأة لصهيب
        page.select_option('#adjEmp', 'e1')
        page.select_option('#adjKind', 'bonus')
        page.fill('#adjAmount', '200')
        page.fill('#adjNote', 'حافز')
        page.click('#adjAddBtn')
        page.wait_for_function("() => document.getElementById('adjBody').innerText.includes('حافز')", timeout=10000)
        e1 = cells('صهيب عمر')
        check('bonus column shows 200', e1[12] == fm(200), (e1[12], fm(200)))
        check('net rises to 3200 after bonus', e1[14] == fm(3200), (e1[14], fm(3200)))
        adj = db_adj()
        check('bonus saved with period 2026-12 and numeric amount',
              any(a['employee_id'] == 'e1' and a['period'] == '2026-12' and a['kind'] == 'bonus'
                  and a['amount'] == 200 for a in adj), adj)

        # 3) إضافة خصم إضافي لسارة
        page.select_option('#adjEmp', 'e2')
        page.select_option('#adjKind', 'deduction')
        page.fill('#adjAmount', '50')
        page.fill('#adjNote', 'خصم تأخير إضافي')
        page.click('#adjAddBtn')
        page.wait_for_function("() => document.getElementById('adjBody').innerText.includes('خصم تأخير إضافي')", timeout=10000)
        e2 = cells('سارة')
        check('extra deduction column shows 50', e2[13] == fm(50), (e2[13], fm(50)))
        check('net falls to 2350 after extra deduction', e2[14] == fm(2350), (e2[14], fm(2350)))

        # 4) مبلغ غير صالح لا يُحفظ
        before = len(db_adj())
        page.fill('#adjAmount', '0')
        page.click('#adjAddBtn')
        page.wait_for_function("() => document.getElementById('msg').textContent.includes('أكبر من صفر')", timeout=5000)
        check('zero amount is rejected with a message and nothing is saved', len(db_adj()) == before)

        # 5) خصم أكبر من المستحق: الصافي صفر ويظهر تنبيه بالمبلغ الزائد
        page.select_option('#adjEmp', 'e3')
        page.select_option('#adjKind', 'deduction')
        page.fill('#adjAmount', '99999')
        page.fill('#adjNote', 'اختبار')
        page.click('#adjAddBtn')
        page.wait_for_function("() => document.getElementById('adjBody').innerText.includes('اختبار')", timeout=10000)
        e3 = cells('خالد')
        check('over-deduction gives net 0', e3[14].startswith(fm(0)), (e3[14], fm(0)))
        check('over-deduction shows excess warning with the excess amount',
              'الخصومات تتجاوز المستحق بمقدار' in e3[14] and fm(98499) in e3[14], e3[14])

        # 6) بنود الشهر السابق لا تظهر في شهر ديسمبر
        check('previous-month item is not listed for December',
              'شهر سابق' not in page.inner_text('#adjBody'))

        # 7) حذف بند خصم سارة فقط
        page.locator('#adjBody tr', has_text='خصم تأخير إضافي').locator('button').click()
        page.wait_for_function("() => !document.getElementById('adjBody').innerText.includes('خصم تأخير إضافي')", timeout=10000)
        e2 = cells('سارة')
        check('deleting the item restores net 2400', e2[14] == fm(2400) and e2[13] == fm(0), (e2[14], e2[13]))
        adj = db_adj()
        check('deletion removed only that item; previous-month item survives',
              not any(a.get('note') == 'خصم تأخير إضافي' for a in adj) and any(a['id'] == 'nov1' for a in adj), adj)

        # 8) ملف CSV يتضمن الأعمدة الجديدة والأرقام
        page.evaluate("() => { window.__lastBlob = null; }")
        page.click('#payCsvBtn')
        page.wait_for_function("() => window.__lastBlob !== null", timeout=5000)
        downloads = [c for c in page.evaluate("() => window.__clicks") if c.get('download')]
        check('CSV file name is payroll-2026-12.csv',
              bool(downloads) and downloads[-1]['download'] == 'payroll-2026-12.csv', downloads)
        csv = page.evaluate("async () => await window.__lastBlob.text()").lstrip('﻿')
        header = csv.splitlines()[0]
        check('CSV header has bonus and extra deduction columns',
              'المكافآت' in header and 'خصومات إضافية' in header, header)
        row = [l for l in csv.splitlines() if l.startswith('صهيب عمر')]
        check('CSV row for e1 has 200.00 bonus, 0.00 extra deduction and 3200.00 net',
              bool(row) and ',200.00,0.00,3200.00' in row[0], row)

        # 9) نص البريد يتضمن المكافآت والإجماليات
        page.click('#payMailBtn')
        page.wait_for_function("() => window.__clicks.some(c => (c.href || '').startsWith('mailto:'))", timeout=5000)
        href = [c['href'] for c in page.evaluate("() => window.__clicks") if c['href'].startswith('mailto:')][-1]
        u = urllib.parse.urlparse(href)
        body = urllib.parse.parse_qs(u.query).get('body', [''])[0]
        check('mail goes to the manager address', u.path == 'darbcoffee.su@gmail.com', u.path)
        check('mail line for e1 includes bonus 200.00',
              'صهيب عمر: غياب 0 يوم، تأخير 0 دقيقة، خصومات 0.00 ر.س، مكافآت 200.00 ر.س، الصافي 3200.00 ر.س' in body,
              body[:300])
        check('mail total includes bonuses 200.00', 'إجمالي المكافآت: 200.00 ر.س' in body, body)
        check('mail total deductions include the manual deduction 99999.00',
              'إجمالي الخصومات: 99999.00 ر.س' in body, body)

        # 10) الترجمات: الإنجليزية والبنغالية والهندية تعرض العناوين بدون بقايا مفاتيح أو أقواس
        page.click(".lang[data-lang='en']")
        page.wait_for_function(
            "() => { const el = document.querySelector(\"[data-i18n='payAdjTitle']\"); "
            "return el && el.textContent.trim() === 'Bonuses and deductions'; }", timeout=10000)
        hdr = page.evaluate(HEADERS_JS, "[data-pane='payroll']")
        check('English headers include Bonuses and Extra deductions',
              'Bonuses' in hdr and 'Extra deductions' in hdr, hdr)
        pane = page.inner_text("[data-pane='payroll']")
        check('payroll pane has no leftover placeholders', '{' not in pane and '}' not in pane)
        for code, word in [('bn', 'বোনাস'), ('hi', 'बोनस')]:
            page.click(f".lang[data-lang='{code}']")
            page.wait_for_timeout(400)
            title = page.inner_text("[data-i18n='payAdjTitle']").strip()
            check(f'{code} title is translated', bool(title) and title != 'payAdjTitle', title)
            hdr = page.evaluate(HEADERS_JS, "[data-pane='payroll']")
            check(f'{code} table has bonus header', any(word in h for h in hdr), hdr)
        page.click(".lang[data-lang='ar']")
        page.wait_for_timeout(300)

        # 11) لا أخطاء برمجية في الصفحة
        check('no page or console errors', not errors, errors)
        print(f'info: resource-load messages ignored: {len(noise)}', noise[:3])
        browser.close()

    failed = [n for n, ok in results if not ok]
    print(f'\n{len(results) - len(failed)}/{len(results)} browser checks passed')
    if failed:
        print('FAILED:', failed)
        sys.exit(1)


if __name__ == '__main__':
    main()
