"""اختبار واجهة حذف الحساب وصفحة الخصوصية وملفات PWA في Chrome، مع قاعدة بيانات وهمية داخل الصفحة."""
import json
import mimetypes
import os
import sys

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
SHELL_FILES = ['index.html', 'privacy.html', 'manifest.json', 'icon.svg', 'icon-192.png', 'icon-512.png',
               'icon-maskable-512.png', 'apple-touch-icon.png']
results = []


def check(name, cond, detail=''):
    results.append((name, bool(cond)))
    print(('PASS ' if cond else 'FAIL ') + name + ('' if cond or not detail else '  -> ' + str(detail)))


def emp(eid, name, uid=None, admin=False, active=True):
    return {'id': eid, 'user_id': uid, 'full_name': name, 'email': eid + '@example.com',
            'is_admin': admin, 'is_active': active, 'work_start': '08:00:00', 'work_end': '20:00:00',
            'work_days': [1, 2, 3, 4, 5, 6, 7], 'grace_minutes': 5, 'created_at': '2026-01-01T00:00:00+03:00'}


def seed(employees, me):
    return {'employees': employees, 'attendance': [], 'leave_requests': [], 'employee_pay': [],
            'payroll_adjustments': [],
            'settings': [{'id': 1, 'office_name': 'DARB | Coffee', 'office_lat': 20.476423, 'office_lng': 45.579114,
                          'radius_m': 15, 'max_accuracy_m': 100, 'manager_email': 'darbcoffee.su@gmail.com'}],
            '__me': me}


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


def find_emp(page, eid):
    return page.evaluate("""(id) => {
      const e = window.__DB.employees.find(x => x.id === id);
      return e ? { id: e.id, name: e.full_name, uid: e.user_id, active: e.is_active, admin: e.is_admin } : null;
    }""", eid)


def run(seed_obj, scenario, dismiss=False):
    errors = []
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True, **CHROME, args=['--no-sandbox'])
        try:
            ctx = browser.new_context(service_workers='block', viewport={'width': 1280, 'height': 900})
            ctx.route('**/*', handle_route)
            ctx.add_init_script('window.__DB = ' + json.dumps(with_history(seed_obj), ensure_ascii=False) + ';')
            page = ctx.new_page()
            page.on('pageerror', lambda e: errors.append('pageerror: ' + str(e)))

            def on_console(m):
                if m.type == 'error' and 'Failed to load resource' not in m.text:
                    errors.append('console: ' + m.text)

            page.on('console', on_console)
            page.on('dialog', (lambda d: d.dismiss()) if dismiss else (lambda d: d.accept()))
            try:
                scenario(page)
            except Exception as e:  # a timed-out wait means the screen never reached the expected state
                check(f'{scenario.__name__} reached its expected screens', False, repr(e)[:300])
        finally:
            browser.close()
    return errors


def s_employee_deletes(page):
    page.goto(ORIGIN)
    wait_visible(page, '#employeeView')
    check('employee screen has exactly one delete button',
          page.locator('#employeeView .js-delete-account').count() == 1)
    check('employee screen links to the privacy policy',
          page.locator("#employeeView a[href='privacy.html']").count() == 1)
    page.click('#employeeView .js-delete-account')
    wait_visible(page, '#authView')
    check('employee sees the success message', wait_text(page, 'تم حذف حسابك'), page.inner_text('#msg'))
    check('employee view is closed after deletion', page.locator('#employeeView').is_hidden())
    e1 = find_emp(page, 'e1')
    check('employee record is anonymised and unlinked from sign-in',
          e1 == {'id': 'e1', 'name': 'حساب محذوف', 'uid': None, 'active': False, 'admin': False}, e1)
    check('sign-in account was removed', page.evaluate("() => window.__DB.__authDeleted === true"))


def s_english_label_and_cancel(page):
    page.goto(ORIGIN)
    wait_visible(page, '#employeeView')
    page.click(".lang[data-lang='en']")
    page.wait_for_function("() => document.documentElement.lang === 'en'", timeout=10000)
    label = page.inner_text('#employeeView .js-delete-account').strip()
    check('English button reads "Delete my account"', label == 'Delete my account', label)
    page.click('#employeeView .js-delete-account')  # the test dismisses the confirmation
    page.wait_for_timeout(800)
    check('cancelling keeps the employee signed in', page.locator('#employeeView').is_visible())
    check('cancelling does not sign the user out', page.evaluate("() => window.__DB.__authDeleted !== true"))
    e1 = find_emp(page, 'e1')
    check('cancelling leaves the record unchanged',
          e1 == {'id': 'e1', 'name': 'صهيب عمر', 'uid': 'u-e1', 'active': True, 'admin': False}, e1)


def s_only_admin_blocked(page):
    page.goto(ORIGIN)
    wait_visible(page, '#adminView')
    page.click(".tabs button[data-tab='settings']")
    wait_visible(page, "[data-pane='settings'] .js-delete-account")
    check('settings tab keeps the name the privacy policy uses',
          'إعدادات الفرع' in page.inner_text(".tabs button[data-tab='settings']"))
    check('settings has exactly one delete button',
          page.locator("[data-pane='settings'] .js-delete-account").count() == 1)
    page.click("[data-pane='settings'] .js-delete-account")
    check('sole admin gets the add-another-admin message', wait_text(page, 'أضف مديراً آخر'), page.inner_text('#msg'))
    check('admin screen stays open', page.locator('#adminView').is_visible())
    check('admin record is untouched',
          find_emp(page, 'adm') == {'id': 'adm', 'name': 'المدير', 'uid': 'u-admin', 'active': True, 'admin': True},
          find_emp(page, 'adm'))


def s_admin_with_backup_admin(page):
    page.goto(ORIGIN)
    wait_visible(page, '#adminView')
    page.click(".tabs button[data-tab='settings']")
    wait_visible(page, "[data-pane='settings'] .js-delete-account")
    page.click("[data-pane='settings'] .js-delete-account")
    wait_visible(page, '#authView')
    check('admin with another active admin can delete the account',
          wait_text(page, 'تم حذف حسابك'), page.inner_text('#msg'))
    check('deleted admin record is anonymised',
          find_emp(page, 'adm') == {'id': 'adm', 'name': 'حساب محذوف', 'uid': None, 'active': False, 'admin': False},
          find_emp(page, 'adm'))
    check('the other admin is untouched',
          find_emp(page, 'adm2') == {'id': 'adm2', 'name': 'مدير ثانٍ', 'uid': 'u-admin2', 'active': True, 'admin': True},
          find_emp(page, 'adm2'))


def s_privacy_and_english(page):
    page.goto(ORIGIN + 'privacy.html')
    wait_visible(page, '#ar')
    check('privacy page opens in Arabic (right-to-left)',
          page.evaluate("() => document.documentElement.dir") == 'rtl' and page.locator('#en').is_hidden())
    body = page.evaluate("() => document.body.textContent")
    check('privacy page has no internal drafting note',
          'قبل نشرها' not in body and 'before publication' not in body)
    page.click("a[data-show='en']")
    wait_visible(page, '#en')
    check('switching to English shows the English section', page.locator('#ar').is_hidden())
    check('English page is left-to-right', page.evaluate("() => document.documentElement.dir") == 'ltr')
    text_en = page.evaluate("() => document.getElementById('en').textContent")
    check('English policy explains in-app account deletion', 'Delete my account' in text_en)


def s_pwa_assets(page):
    page.goto(ORIGIN)
    wait_visible(page, '#employeeView')  # the signed-in employee lands on the employee screen
    info = page.evaluate("""async () => {
      const m = await (await fetch('manifest.json')).json();
      const icons = [];
      for (const ic of m.icons) {
        const r = await fetch(ic.src);
        icons.push({ src: ic.src, status: r.status, purpose: ic.purpose, sizes: ic.sizes });
      }
      const sw = await (await fetch('sw.js')).text();
      return { icons, cache: /const CACHE = 'attendance-v[0-9]+'/.test(sw), shell: sw.includes("'privacy.html'"),
               lang: m.lang, dir: m.dir };
    }""")
    for ic in info['icons']:
        check(f"manifest icon {ic['src']} is served", ic['status'] == 200, ic)
    check('manifest has a 512px "any" PNG and a maskable icon',
          any(i['sizes'] == '512x512' and i['purpose'] == 'any' and i['src'].endswith('.png') for i in info['icons'])
          and any(i['purpose'] == 'maskable' for i in info['icons']))
    check('service worker uses a versioned attendance cache', info['cache'])
    check('service worker precaches the privacy page', info['shell'])
    check('manifest declares Arabic right-to-left', info['lang'] == 'ar' and info['dir'] == 'rtl', info)
    check('apple-touch-icon link is present', page.locator("link[rel='apple-touch-icon']").count() == 1)


def main():
    missing = [f for f in SHELL_FILES if not os.path.isfile(os.path.join(APP, f))]
    check('every service-worker shell file exists on disk', not missing, missing)

    staff = [emp('adm', 'المدير', uid='u-admin', admin=True), emp('e1', 'صهيب عمر', uid='u-e1')]
    lone_admin = [emp('adm', 'المدير', uid='u-admin', admin=True)]
    two_admins = [emp('adm', 'المدير', uid='u-admin', admin=True), emp('adm2', 'مدير ثانٍ', uid='u-admin2', admin=True)]

    errors = []
    errors += run(seed(staff, 'u-e1'), s_employee_deletes)
    errors += run(seed(staff, 'u-e1'), s_english_label_and_cancel, dismiss=True)
    errors += run(seed(lone_admin, 'u-admin'), s_only_admin_blocked)
    errors += run(seed(two_admins, 'u-admin'), s_admin_with_backup_admin)
    errors += run(seed(staff, 'u-e1'), s_privacy_and_english)
    errors += run(seed(staff, 'u-e1'), s_pwa_assets)
    check('no page or console errors across all scenarios', not errors, errors)

    failed = [n for n, ok in results if not ok]
    print(f'\n{len(results) - len(failed)}/{len(results)} store-readiness checks passed')
    if failed:
        print('FAILED:', failed)
        sys.exit(1)


if __name__ == '__main__':
    main()
