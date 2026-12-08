"""اختبار صلاحيات المشرفين في Chrome: ما يراه كل دور وما ينفّذه، مع قاعدة بيانات وهمية داخل الصفحة.
الأدوار: المدير، ومشرف بعرض الحضور، ومشرف بتصحيح الحضور، ومشرف بالإجازات، ومشرف برمز QR فقط، وموظف عادي.
الاختبار لا يتصل بأي خادم حقيقي."""
import json
import mimetypes
import os
import sys
from datetime import datetime, timedelta, timezone

from playwright.sync_api import sync_playwright

APP = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
ORIGIN = 'https://yahlaa77.github.io/attendance-app/'
HERE = os.path.dirname(os.path.abspath(__file__))
FAKE = open(os.path.join(HERE, 'fake_supabase.js'), encoding='utf-8').read()
# مسار Chrome من CHROME_PATH إن وُجد، وإلا متصفح Playwright المدمج
CHROME = {'executable_path': os.environ['CHROME_PATH']} if os.environ.get('CHROME_PATH') else {}

RIYADH = timezone(timedelta(hours=3))
TODAY_S = datetime.now(RIYADH).date().isoformat()
YEST_S = (datetime.now(RIYADH).date() - timedelta(days=1)).isoformat()

results = []


def check(name, cond, detail=''):
    results.append((name, bool(cond)))
    print(('PASS ' if cond else 'FAIL ') + name + ('' if cond or not detail else '  -> ' + str(detail)))


def with_history(seed):
    """سجلات الدوام بتاريخ سريان قديم، كما تفعل التعبئة في effective_dating.sql"""
    seed['employee_schedule_history'] = [{'employee_id': e['id'], 'valid_from': '2020-01-01',
                                          'work_start': e.get('work_start', '08:00:00'),
                                          'work_end': e.get('work_end', '20:00:00'),
                                          'work_days': e.get('work_days', [1, 2, 3, 4, 5, 6, 7]),
                                          'grace_minutes': e.get('grace_minutes', 5)} for e in seed.get('employees', [])]
    return seed


def emp(eid, name, uid=None, admin=False, active=True, perms=None):
    e = {'id': eid, 'user_id': uid, 'full_name': name, 'email': eid + '@example.com',
         'is_admin': admin, 'is_active': active, 'work_start': '08:00:00', 'work_end': '20:00:00',
         'work_days': [1, 2, 3, 4, 5, 6, 7], 'grace_minutes': 5, 'created_at': '2026-01-01T00:00:00+03:00'}
    if perms is not None:
        e['permissions'] = perms
    return e


def make_seed(me):
    """الموظفون السبعة كلهم نشطون، ولكل دور موظف واحد. 'me' هو معرّف الدخول الحالي"""
    return {
        'employees': [
            emp('adm', 'المدير', uid='u-admin', admin=True),
            emp('sv', 'منى المشاهدة', uid='u-view', perms=['attendance_view']),
            emp('sf', 'ليلى المصححة', uid='u-fix', perms=['attendance_fix']),
            emp('sd', 'عمر المعتمد', uid='u-dec', perms=['leave_decide']),
            emp('sq', 'نورة الاستقبال', uid='u-qr', perms=['qr']),
            emp('e1', 'صهيب عمر', uid='u-e1'),
            emp('e2', 'سارة'),
        ],
        'attendance': [{'id': 'a1', 'employee_id': 'e1', 'work_date': TODAY_S,
                        'check_in_at': f'{TODAY_S}T08:00:00+03:00', 'check_in_status': 'on_time',
                        'check_out_at': None, 'check_out_status': None}],
        'leave_requests': [
            {'id': 'lv1', 'employee_id': 'e2', 'start_date': TODAY_S, 'end_date': TODAY_S,
             'reason': 'موعد طبي', 'status': 'pending', 'created_at': '2026-12-07T10:00:00Z'},
            {'id': 'lv2', 'employee_id': 'sd', 'start_date': TODAY_S, 'end_date': TODAY_S,
             'reason': 'شخصي', 'status': 'pending', 'created_at': '2026-12-07T11:00:00Z'},
        ],
        'employee_pay': [],
        'payroll_adjustments': [],
        'audit_log': [{'id': 9001, 'changed_at': '2026-12-07T09:00:00Z', 'actor_id': 'adm', 'table_name': 'employees',
                       'row_key': 'e2', 'action': 'update', 'reason': 'منح صلاحيات',
                       'old_row': {'permissions': []}, 'new_row': {'permissions': ['attendance_view', 'qr']}}],
        'settings': [{'id': 1, 'office_name': 'DARB | Coffee', 'office_lat': 20.476423, 'office_lng': 45.579114,
                      'radius_m': 15, 'max_accuracy_m': 100, 'manager_email': 'darbcoffee.su@gmail.com'}],
        '__me': me,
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


def visible_tabs(page):
    return page.eval_on_selector_all(".tabs button[data-tab]",
                                     "bs => bs.filter(b => !b.classList.contains('hidden')).map(b => b.dataset.tab)")


def active_tab(page):
    return page.evaluate("() => document.querySelector('.tabs button.active')?.dataset.tab || ''")


def rpc_error(page, name, args=None):
    """يستدعي الدالة كما يفعل التطبيق، ويعيد رسالة الخطأ أو نصاً فارغاً"""
    return page.evaluate("async ([n, a]) => { const r = await sb.rpc(n, a); return r.error ? r.error.message : ''; }",
                         [name, args or {}])


def open_panel(page):
    """المشرف يفتح لوحته من شاشته الشخصية"""
    wait_visible(page, '#employeeView')
    page.click('#supPanelBtn')
    wait_visible(page, '#adminView')


def pick_day(page, d):
    page.fill('#todayPick', d)
    page.dispatch_event('#todayPick', 'change')
    page.wait_for_function("(d) => typeof todayState !== 'undefined' && todayState.day === d && "
                           "document.querySelectorAll('#todayBody tr').length > 0", arg=d, timeout=10000)


def s_manager(page):
    page.goto(ORIGIN + '?lang=ar')
    wait_visible(page, '#adminView')
    tabs = visible_tabs(page)
    check('manager sees all seven tabs', len(tabs) == 7, tabs)
    check('manager gets no supervisor card or back button', not page.is_visible('#supCard') and not page.is_visible('#supBackBtn'))
    check('manager opens on the QR tab', active_tab(page) == 'qr', active_tab(page))
    page.wait_for_function("() => qrLoaded === true", timeout=10000)
    check('the static QR code has no timer or countdown', page.evaluate("() => typeof qrTimer === 'undefined' && document.getElementById('qrCountdown') === null"))
    page.click(".tabs button[data-tab='today']")
    check('leaving the QR tab keeps the same code', page.evaluate("() => qrLoaded === true"))

    page.click(".tabs button[data-tab='employees']")
    page.wait_for_function("() => document.querySelectorAll('#empBody tr').length === 7", timeout=10000)
    badges = page.eval_on_selector_all('#empBody .badge.warn', 'els => els.map(e => e.textContent.trim())')
    check('employee list marks one manager and four supervisors',
          sorted(badges) == sorted(['مدير', 'مشرف', 'مشرف', 'مشرف', 'مشرف']), badges)

    page.click("#empBody button[onclick=\"editEmployee('e2')\"]")
    check('permission boxes are enabled for a staff member',
          page.eval_on_selector_all('.perm-cb', 'els => els.length === 4 && els.every(e => !e.disabled)'))
    page.check(".perm-cb[value='attendance_fix']")
    check('ticking fix also ticks view', page.is_checked(".perm-cb[value='attendance_view']"))
    page.check(".perm-cb[value='qr']")
    page.uncheck(".perm-cb[value='attendance_view']")
    check('unticking view also unticks fix', not page.is_checked(".perm-cb[value='attendance_fix']"))
    page.check(".perm-cb[value='attendance_view']")
    page.check(".perm-cb[value='attendance_fix']")
    page.click('#saveEmpBtn')
    page.wait_for_function("() => (window.__DB.employees.find(e => e.id === 'e2').permissions || []).length === 3",
                           timeout=10000)
    saved = page.evaluate("() => window.__DB.employees.find(e => e.id === 'e2').permissions")
    check('saving stores the chosen permissions', sorted(saved) == ['attendance_fix', 'attendance_view', 'qr'], saved)

    page.click('#resetEmpBtn')
    page.check('#empAdmin')
    check('ticking manager disables and clears the permission boxes',
          page.eval_on_selector_all('.perm-cb', 'els => els.every(e => e.disabled && !e.checked)'))
    page.uncheck('#empAdmin')
    check('unticking manager enables the permission boxes again',
          page.eval_on_selector_all('.perm-cb', 'els => els.every(e => !e.disabled)'))

    page.click("#empBody button[onclick=\"editEmployee('adm')\"]")
    page.uncheck('#empAdmin')
    page.click('#saveEmpBtn')
    check('the last active manager cannot be demoted', wait_text(page, 'آخر مدير نشط'), page.inner_text('#msg'))
    check('the manager record stays a manager',
          page.evaluate("() => window.__DB.employees.find(e => e.id === 'adm').is_admin === true"))

    page.click(".tabs button[data-tab='audit']")
    page.wait_for_function("() => document.querySelectorAll('#auditBody tr').length >= 1", timeout=10000)
    audit = page.inner_text('#auditBody')
    check('audit shows the permission change in Arabic',
          'صلاحيات المشرف' in audit and 'عرض رمز QR للحضور' in audit, audit[:300])


def s_viewer(page):
    page.goto(ORIGIN + '?lang=ar')
    wait_visible(page, '#employeeView')
    check('a supervisor lands on the staff screen', not page.is_visible('#adminView'))
    check('a supervisor sees the panel card', page.is_visible('#supCard'))
    open_panel(page)
    tabs = visible_tabs(page)
    check('a viewer sees only the attendance tab', tabs == ['today'], tabs)
    page.wait_for_function("() => document.querySelectorAll('#todayBody tr').length > 0", timeout=15000)
    count = page.evaluate("() => document.querySelectorAll('#todayBody tr').length")
    check('a viewer sees the whole active staff list', count == 7, count)
    edits = page.evaluate("() => document.querySelectorAll('.js-edit-att').length")
    check('a viewer gets no correction buttons', edits == 0, edits)
    page.evaluate("() => openTab('employees')")
    check('a viewer cannot open a manager-only tab', active_tab(page) == 'today', active_tab(page))
    check('a viewer cannot read the QR code', 'ليس لديك صلاحية' in rpc_error(page, 'admin_current_qr'))
    fix = rpc_error(page, 'admin_set_attendance', {'p_employee_id': 'e2', 'p_work_date': YEST_S,
                                                    'p_check_in': None, 'p_check_out': None, 'p_reason': 'تجربة'})
    check('a viewer cannot submit a correction', 'ليس لديك صلاحية' in fix, fix)

    page.click('#supBackBtn')
    wait_visible(page, '#employeeView')
    check('the back button returns to the staff screen with the card', page.is_visible('#supCard'))
    page.click(".lang[data-lang='en']")
    page.wait_for_timeout(300)
    check('the panel card is translated', page.inner_text('#supPanelBtn').strip() == 'Supervisor panel',
          page.inner_text('#supPanelBtn'))
    page.click(".lang[data-lang='ar']")
    page.wait_for_timeout(300)


def s_fixer(page):
    page.goto(ORIGIN + '?lang=ar')
    open_panel(page)
    tabs = visible_tabs(page)
    check('a fixer sees only the attendance tab', tabs == ['today'], tabs)
    pick_day(page, YEST_S)
    keys = page.eval_on_selector_all('.js-edit-att', 'els => els.map(e => e.dataset.emp)')
    check('a fixer can correct everyone except himself', sorted(keys) == ['adm', 'e1', 'e2', 'sd', 'sq', 'sv'], keys)

    page.click(".js-edit-att[data-emp='e2']")
    wait_visible(page, '#attEdit')
    page.fill('#attIn', f'{YEST_S}T08:30')
    page.fill('#attReason', 'تصحيح من الفاحص')
    page.click('#attSave')
    page.wait_for_function("() => (window.__DB.attendance || []).some(r => r.employee_id === 'e2')", timeout=10000)
    by = page.evaluate("() => (window.__DB.attendance.find(r => r.employee_id === 'e2') || {}).corrected_by")
    check('the correction is recorded under the fixer', by == 'sf', by)
    check('a fixer cannot read the QR code', 'ليس لديك صلاحية' in rpc_error(page, 'admin_current_qr'))


def s_decider(page):
    page.goto(ORIGIN + '?lang=ar')
    open_panel(page)
    tabs = visible_tabs(page)
    check('a decider sees only the leave tab', tabs == ['leave'], tabs)
    page.wait_for_function("() => document.querySelectorAll('#leaveBody tr').length === 2", timeout=10000)
    rows = page.evaluate("() => [...document.querySelectorAll('#leaveBody tr')].map(tr => "
                         "({ name: (tr.querySelector('td')?.textContent || '').trim(), buttons: tr.querySelectorAll('button').length }))")
    by_name = {r['name']: r['buttons'] for r in rows}
    check('leave requests show staff names and a colleague request has both buttons',
          by_name.get('سارة') == 2, rows)
    check('a decider has no buttons on his own request', by_name.get('عمر المعتمد') == 0, rows)
    page.click("#leaveBody tr:has-text('سارة') button.btn-primary")
    page.wait_for_function("() => window.__DB.leave_requests.find(l => l.id === 'lv1').status === 'approved'",
                           timeout=10000)
    own = page.evaluate("() => window.__DB.leave_requests.find(l => l.id === 'lv2').status")
    check('approving a colleague request stores the decision, his own stays pending', own == 'pending', own)


def s_qr(page):
    page.goto(ORIGIN + '?lang=ar')
    open_panel(page)
    tabs = visible_tabs(page)
    check('a QR holder sees only the QR tab', tabs == ['qr'], tabs)
    page.wait_for_function("() => qrLoaded === true", timeout=10000)
    check('the static QR code has no timer or countdown', page.evaluate("() => typeof qrTimer === 'undefined' && document.getElementById('qrCountdown') === null"))
    check('a QR holder can read the code', rpc_error(page, 'admin_current_qr') == '')
    page.click('#supBackBtn')
    wait_visible(page, '#employeeView')
    check('leaving the QR screen clears the code', page.evaluate("() => qrLoaded === false"))


def s_staff(page):
    page.goto(ORIGIN + '?lang=ar')
    wait_visible(page, '#employeeView')
    check('a plain staff member gets no supervisor card', not page.is_visible('#supCard'))
    check('a plain staff member cannot read the QR code', 'ليس لديك صلاحية' in rpc_error(page, 'admin_current_qr'))


def run(scenario, me, patch=None):
    errors = []
    seed = with_history(make_seed(me))
    if patch:
        patch(seed)
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True, **CHROME, args=['--no-sandbox'])
        try:
            ctx = browser.new_context(service_workers='block', viewport={'width': 1280, 'height': 900})
            ctx.route('**/*', handle_route)
            ctx.add_init_script('window.__DB = ' + json.dumps(seed, ensure_ascii=False) + ';')
            page = ctx.new_page()
            page.on('pageerror', lambda e: errors.append('pageerror: ' + str(e)))

            def on_console(m):
                if m.type == 'error' and 'Failed to load resource' not in m.text:
                    errors.append('console: ' + m.text)

            page.on('console', on_console)
            page.on('dialog', lambda d: d.accept())
            try:
                scenario(page)
            except Exception as e:  # انتهاء المهلة يعني أن الشاشة لم تصل إلى الحالة المتوقعة
                check(f'{scenario.__name__} reached its expected screens', False, repr(e)[:300])
        finally:
            browser.close()
    return errors


def patch_unlinked_staff(seed):
    """صهيب عمر أضاف المدير بريده ولم يُربط حسابه بعد، والبريد مؤكد"""
    for e in seed['employees']:
        if e['id'] == 'e1':
            e['user_id'] = None
    seed['__meEmail'] = 'e1@example.com'
    seed['__meConfirmed'] = True


def patch_stranger(seed):
    """حساب مؤكد لا يوجد له سجل موظف"""
    seed['__meEmail'] = 'stranger@example.invalid'
    seed['__meConfirmed'] = True


def s_claim(page):
    page.goto(ORIGIN + '?lang=ar')
    wait_visible(page, '#employeeView')
    linked = page.evaluate("() => window.__DB.employees.find(e => e.id === 'e1').user_id")
    check('a confirmed first sign-in links the employee the manager added', linked == 'u-e1', linked)


def s_stranger(page):
    page.goto(ORIGIN + '?lang=ar')
    page.wait_for_function("() => document.getElementById('msg').classList.contains('error')", timeout=10000)
    check('an account with no employee record is refused', 'اطلب من المدير' in (page.text_content('#msg') or ''))
    check('the refused account stays on the sign-in screen', page.is_visible('#authView'))


SCENARIOS = [(s_manager, 'u-admin'), (s_viewer, 'u-view'), (s_fixer, 'u-fix'),
             (s_decider, 'u-dec'), (s_qr, 'u-qr'), (s_staff, 'u-e1')]


def main():
    errors = []
    for scenario, me in SCENARIOS:
        errors += run(scenario, me)
    errors += run(s_claim, 'u-e1', patch_unlinked_staff)
    errors += run(s_stranger, 'u-stranger', patch_stranger)
    check('no page or console errors', not errors, errors)
    failed = [n for n, ok in results if not ok]
    print(f'\n{len(results) - len(failed)}/{len(results)} browser checks passed')
    if failed:
        print('FAILED:', failed)
        sys.exit(1)


if __name__ == '__main__':
    main()
