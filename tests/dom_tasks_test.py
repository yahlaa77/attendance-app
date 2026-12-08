"""اختبار المهام اليومية في Chrome: ما يراه الموظف والمشرف والمدير، وما ينفّذه كل دور.
الأدوار: المدير، ومشرف بصلاحية tasks، وموظف له مهام اليوم، وموظف بلا مهام، ومشرف برمز QR فقط.
قاعدة البيانات وهمية داخل الصفحة، والاختبار لا يتصل بأي خادم حقيقي."""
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
_TODAY = datetime.now(RIYADH).date()
TODAY_S = _TODAY.isoformat()
YEST_S = (_TODAY - timedelta(days=1)).isoformat()
TOMORROW_S = (_TODAY + timedelta(days=1)).isoformat()
PLUS61_S = (_TODAY + timedelta(days=61)).isoformat()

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


def task(tid, emp_id, day, title, details=None, done_at=None):
    return {'id': tid, 'employee_id': emp_id, 'work_date': day, 'title': title, 'details': details,
            'done_at': done_at, 'created_by': 'u-admin', 'created_at': f'{day}T07:00:00+03:00'}


def make_seed(me):
    """مهام اليوم: t1 لم تُنجز، t2 أُنجزت، t3 لموظف آخر. وt4 للغد، وt6 و t7 للأمس"""
    return {
        'employees': [
            emp('adm', 'المدير', uid='u-admin', admin=True),
            emp('sup', 'طارق المشرف', uid='u-tasks', perms=['tasks']),
            emp('sq', 'نورة الاستقبال', uid='u-qr', perms=['qr']),
            emp('e1', 'صهيب عمر', uid='u-e1'),
            emp('e2', 'سارة', uid='u-e2'),
            emp('e3', 'خالد', uid='u-e3', active=False),
            emp('e4', 'ريم', uid='u-e4'),
        ],
        'daily_tasks': [
            task('t1', 'e1', TODAY_S, 'تنظيف الماكينة', details='بعد الإغلاق'),
            task('t2', 'e1', TODAY_S, 'ترتيب المخزن', done_at=f'{TODAY_S}T09:00:00+03:00'),
            task('t3', 'e2', TODAY_S, 'تجهيز الحليب'),
            task('t4', 'e1', TOMORROW_S, 'جرد الأكواب'),
            task('t6', 'e2', YEST_S, 'تنظيف الأرضية', done_at=f'{YEST_S}T18:00:00+03:00'),
            task('t7', 'e1', YEST_S, 'تعقيم الطاولات'),
        ],
        'attendance': [],
        'leave_requests': [],
        'employee_pay': [],
        'payroll_adjustments': [],
        'audit_log': [],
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


def clear_msg(page):
    """يمسح الرسالة قبل كل إجراء، حتى لا تنجح فحوص قديمة بالخطأ"""
    page.evaluate("() => { document.getElementById('msg').textContent = ''; }")


def visible_tabs(page):
    return page.eval_on_selector_all(".tabs button[data-tab]",
                                     "bs => bs.filter(b => !b.classList.contains('hidden')).map(b => b.dataset.tab)")


def rpc_error(page, name, args=None):
    """يستدعي الدالة كما يفعل التطبيق، ويعيد رسالة الخطأ أو نصاً فارغاً"""
    return page.evaluate("async ([n, a]) => { const r = await sb.rpc(n, a); return r.error ? r.error.message : ''; }",
                         [name, args or {}])


def open_panel(page):
    """المشرف يفتح لوحته من شاشته الشخصية"""
    wait_visible(page, '#employeeView')
    page.click('#supPanelBtn')
    wait_visible(page, '#adminView')


def wait_rows(page, n):
    page.wait_for_function("(n) => document.querySelectorAll('#taskBody tr').length === n", arg=n, timeout=10000)


def set_day(page, d, rows):
    """يختار يوماً في منتقي التاريخ وينتظر حتى تُرسم مهامه"""
    page.fill('#taskDay', d)
    page.dispatch_event('#taskDay', 'change')
    wait_rows(page, rows)


def db_task(page, tid):
    return page.evaluate("(id) => (window.__DB.daily_tasks || []).find(x => x.id === id) || null", tid)


def wait_done(page, tid, done):
    try:
        page.wait_for_function(
            "([id, want]) => { const t = (window.__DB.daily_tasks || []).find(x => x.id === id);"
            " return !!t && ((t.done_at != null) === want); }",
            arg=[tid, done], timeout=10000)
        return True
    except Exception:
        return False


def wait_gone(page, tid):
    try:
        page.wait_for_function("(id) => !(window.__DB.daily_tasks || []).some(x => x.id === id)", arg=tid,
                               timeout=10000)
        return True
    except Exception:
        return False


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


def s_manager_tasks(page):
    page.goto(ORIGIN + '?lang=ar')
    wait_visible(page, '#adminView')
    tabs = visible_tabs(page)
    check('the manager sees eight tabs, daily tasks among them', len(tabs) == 8 and 'tasks' in tabs, tabs)

    page.click(".tabs button[data-tab='employees']")
    page.wait_for_function("() => document.querySelectorAll('#empBody tr').length === 7", timeout=10000)
    page.click("#empBody button[onclick=\"editEmployee('e2')\"]")
    check('the employee form offers the task permission among five boxes',
          page.eval_on_selector_all('.perm-cb', 'els => els.length === 5 && els.every(e => !e.disabled)')
          and page.locator(".perm-cb[value='tasks']").count() == 1)
    label = page.eval_on_selector(".perm-cb[value='tasks']", "el => el.parentElement.textContent.trim()")
    check('the task permission has its Arabic label', label == 'توزيع المهام اليومية ومتابعتها', label)
    page.check(".perm-cb[value='tasks']")
    page.click('#saveEmpBtn')
    page.wait_for_function("() => (window.__DB.employees.find(e => e.id === 'e2').permissions || []).includes('tasks')",
                           timeout=10000)
    saved = page.evaluate("() => window.__DB.employees.find(e => e.id === 'e2').permissions")
    check('the manager grants the task permission and it is stored', saved == ['tasks'], saved)


def s_supervisor(page):
    page.goto(ORIGIN + '?lang=ar')
    open_panel(page)
    tabs = visible_tabs(page)
    check('a task holder sees only the daily tasks tab', tabs == ['tasks'], tabs)
    page.wait_for_function("() => document.querySelectorAll('#taskEmpList .task-emp-cb').length > 0", timeout=10000)
    names = page.eval_on_selector_all('#taskEmpList .task-emp-cb', 'els => els.map(e => e.parentElement.textContent.trim())')
    check('the staff list holds active staff only', len(names) == 6 and not any('خالد' in n for n in names), names)

    page.check('#taskAll')
    check('select all ticks every active staff member',
          page.eval_on_selector_all('.task-emp-cb', 'els => els.length > 0 && els.every(e => e.checked)'))
    page.uncheck('#taskAll')
    check('clearing select all unticks everyone',
          page.eval_on_selector_all('.task-emp-cb', 'els => els.every(e => !e.checked)'))

    wait_rows(page, 3)
    summary = page.inner_text('#taskSummary').strip()
    check("today's summary counts the finished tasks", summary == 'أنجز 1 من 3', summary)

    clear_msg(page)
    page.click('#taskAddBtn')
    check('assigning with nobody selected is refused', wait_text(page, 'اختر موظفاً واحداً على الأقل.'),
          page.inner_text('#msg'))
    page.check(".task-emp-cb[value='e1']")
    clear_msg(page)
    page.click('#taskAddBtn')
    check('a task needs a title', wait_text(page, 'عنوان المهمة مطلوب'), page.inner_text('#msg'))

    set_day(page, YEST_S, 2)
    page.fill('#taskTitle', 'مهمة قديمة')
    clear_msg(page)
    page.click('#taskAddBtn')
    check('a past day cannot receive a new task', wait_text(page, 'تاريخ المهمة يجب أن يكون'), page.inner_text('#msg'))

    set_day(page, PLUS61_S, 1)
    clear_msg(page)
    page.click('#taskAddBtn')
    check('a date more than 60 days ahead is refused', wait_text(page, 'تاريخ المهمة يجب أن يكون'),
          page.inner_text('#msg'))
    check('the chosen staff stay ticked while the day changes', page.is_checked(".task-emp-cb[value='e1']"))

    set_day(page, TODAY_S, 3)
    page.check(".task-emp-cb[value='e2']")
    page.fill('#taskTitle', 'تنظيف الثلاجات')
    clear_msg(page)
    page.click('#taskAddBtn')
    check('one task goes to each chosen employee', wait_text(page, 'تم توزيع المهمة على 2 من الموظفين.'),
          page.inner_text('#msg'))
    fresh = page.evaluate("() => (window.__DB.daily_tasks || []).filter(t => t.title === 'تنظيف الثلاجات')"
                          ".map(t => ({ e: t.employee_id, d: t.work_date, x: t.details }))")
    check('the tasks are stored for today, without details',
          sorted(r['e'] for r in fresh) == ['e1', 'e2'] and all(r['d'] == TODAY_S and r['x'] is None for r in fresh),
          fresh)
    check('the form is cleared after the assignment',
          page.input_value('#taskTitle') == '' and page.eval_on_selector_all('.task-emp-cb:checked', 'els => els.length') == 0)
    wait_rows(page, 5)
    summary = page.inner_text('#taskSummary').strip()
    check('the summary counts the new tasks', summary == 'أنجز 1 من 5', summary)

    err = rpc_error(page, 'admin_add_task', {'p_employee_id': 'e1', 'p_work_date': TODAY_S,
                                              'p_title': 'ع' * 201, 'p_details': None})
    check('the server also refuses a title over 200 characters', 'عنوان المهمة مطلوب' in err, err)
    err = rpc_error(page, 'admin_add_task', {'p_employee_id': 'e1', 'p_work_date': TODAY_S,
                                              'p_title': 'اختبار', 'p_details': 'ت' * 1001})
    check('the server also refuses details over 1000 characters', 'تفاصيل المهمة لا تتجاوز' in err, err)
    err = rpc_error(page, 'admin_add_task', {'p_employee_id': 'e3', 'p_work_date': TODAY_S,
                                              'p_title': 'اختبار', 'p_details': None})
    check('an inactive employee cannot be given a task', 'الموظف غير موجود' in err, err)

    clear_msg(page)
    page.click("#taskBody button[data-act='done'][data-id='t1']")
    check('the manager can mark a pending task done', wait_done(page, 't1', True), db_task(page, 't1'))
    page.wait_for_selector("#taskBody button[data-act='done'][data-id='t1'][data-next='0']", timeout=10000)
    page.click("#taskBody button[data-act='done'][data-id='t1']")
    check('and undo it again', wait_done(page, 't1', False), db_task(page, 't1'))

    page.wait_for_selector("#taskBody button[data-act='del'][data-id='t3']", timeout=10000)
    page.click("#taskBody button[data-act='del'][data-id='t3']")
    check('a pending task can be deleted', wait_gone(page, 't3'), db_task(page, 't3'))
    wait_rows(page, 4)
    check('a finished task has no delete button', page.locator("button[data-act='del'][data-id='t2']").count() == 0)
    err = rpc_error(page, 'admin_delete_task', {'p_task_id': 't2'})
    check('a finished task cannot be deleted even by request', 'لا يمكن حذف هذه المهمة' in err, err)

    set_day(page, YEST_S, 2)
    summary = page.inner_text('#taskSummary').strip()
    check("yesterday's summary is its own", summary == 'أنجز 1 من 2', summary)
    clear_msg(page)
    page.click("#taskBody button[data-act='done'][data-id='t7']")
    check("the manager can correct yesterday's completion too", wait_done(page, 't7', True), db_task(page, 't7'))

    set_day(page, TOMORROW_S, 1)
    page.check(".task-emp-cb[value='e2']")
    page.fill('#taskTitle', 'مهمة الغد')
    clear_msg(page)
    page.click('#taskAddBtn')
    check('a task can be set for tomorrow', wait_text(page, 'تم توزيع المهمة على 1 من الموظفين.'),
          page.inner_text('#msg'))
    tomorrow = page.evaluate("() => (window.__DB.daily_tasks || []).filter(t => t.title === 'مهمة الغد')"
                             ".map(t => [t.employee_id, t.work_date])")
    check('the tomorrow task is stored for the chosen employee', tomorrow == [['e2', TOMORROW_S]], tomorrow)

    page.click(".lang[data-lang='en']")
    page.wait_for_timeout(300)
    tab_en = page.text_content(".tabs button[data-tab='tasks']").strip()
    check('the tab name is translated', tab_en == 'Daily tasks', tab_en)
    page.click(".lang[data-lang='ar']")
    page.wait_for_timeout(300)


def s_staff_tasks(page):
    page.goto(ORIGIN + '?lang=ar')
    wait_visible(page, '#employeeView')
    wait_visible(page, '#myTasksCard')
    page.wait_for_function("() => document.querySelectorAll('#myTasksList .js-task-done').length === 2", timeout=10000)
    text = page.inner_text('#myTasksList')
    check("a staff member sees today's two tasks, with details",
          'تنظيف الماكينة' in text and 'بعد الإغلاق' in text and 'ترتيب المخزن' in text, text)
    check("tomorrow's, yesterday's and a colleague's tasks stay hidden",
          not any(x in text for x in ['جرد الأكواب', 'تعقيم الطاولات', 'تجهيز الحليب']), text)
    checked = page.eval_on_selector_all('#myTasksList .js-task-done', 'els => els.map(e => [e.dataset.id, e.checked])')
    check('a finished task shows as ticked', sorted(checked) == [['t1', False], ['t2', True]], checked)

    clear_msg(page)
    page.click(".js-task-done[data-id='t1']")
    check('ticking a task stores the completion', wait_done(page, 't1', True), db_task(page, 't1'))
    check('the success message is shown', wait_text(page, 'تم تحديث حالة المهمة.'), page.inner_text('#msg'))
    page.wait_for_selector(".js-task-done[data-id='t1']:checked", timeout=10000)
    page.click(".js-task-done[data-id='t2']")
    check('unticking a task on its own day clears it', wait_done(page, 't2', False), db_task(page, 't2'))

    err = rpc_error(page, 'task_set_done', {'p_task_id': 't7', 'p_done': True})
    check("a staff member cannot change yesterday's task", 'لا يمكن تعديل إلا مهام اليوم' in err, err)
    err = rpc_error(page, 'task_set_done', {'p_task_id': 't4', 'p_done': True})
    check("nor a task due tomorrow", 'لا يمكن تعديل إلا مهام اليوم' in err, err)
    err = rpc_error(page, 'task_set_done', {'p_task_id': 't3', 'p_done': True})
    check("nor a colleague's task", 'المهمة غير موجودة' in err, err)
    err = rpc_error(page, 'admin_add_task', {'p_employee_id': 'e2', 'p_work_date': TODAY_S,
                                              'p_title': 'اختبار', 'p_details': None})
    check('a staff member cannot assign tasks', 'ليس لديك صلاحية' in err, err)
    err = rpc_error(page, 'admin_set_task_done', {'p_task_id': 't1', 'p_done': False})
    check('a staff member cannot correct completion', 'ليس لديك صلاحية' in err, err)

    page.click(".lang[data-lang='en']")
    page.wait_for_timeout(300)
    title_en = page.text_content('#myTasksCard .card-title').strip()
    check('the staff card title is translated', title_en == "Today's tasks", title_en)
    page.click(".lang[data-lang='ar']")


def s_staff_idle(page):
    page.goto(ORIGIN + '?lang=ar')
    wait_visible(page, '#employeeView')
    page.wait_for_function("() => { const b = document.getElementById('myLeaveBody');"
                           " return !!b && b.innerHTML.length > 0; }", timeout=10000)
    check('no tasks today means the tasks card stays hidden', not page.is_visible('#myTasksCard'))


def s_qr_only(page):
    page.goto(ORIGIN + '?lang=ar')
    open_panel(page)
    tabs = visible_tabs(page)
    check('a QR holder does not see the tasks tab', tabs == ['qr'], tabs)
    err = rpc_error(page, 'admin_add_task', {'p_employee_id': 'e1', 'p_work_date': TODAY_S,
                                              'p_title': 'اختبار', 'p_details': None})
    check('a QR holder cannot assign tasks', 'ليس لديك صلاحية' in err, err)


def s_manager_audit(page):
    page.goto(ORIGIN + '?lang=ar')
    wait_visible(page, '#adminView')
    page.click(".tabs button[data-tab='tasks']")
    page.wait_for_function("() => document.querySelectorAll('#taskEmpList .task-emp-cb').length === 6", timeout=10000)
    page.check(".task-emp-cb[value='e1']")
    page.fill('#taskTitle', 'اختبار السجل')
    clear_msg(page)
    page.click('#taskAddBtn')
    check('the manager assigns a task that the audit log should show', wait_text(page, 'تم توزيع المهمة على 1 من الموظفين.'),
          page.inner_text('#msg'))
    page.click(".tabs button[data-tab='audit']")
    page.wait_for_function("() => document.querySelectorAll('#auditBody tr').length >= 1", timeout=10000)
    audit = page.inner_text('#auditBody')
    check('the audit log names the daily tasks table in Arabic and shows the task title',
          'المهام اليومية' in audit and 'اختبار السجل' in audit and 'daily_tasks' not in audit, audit[:300])


SCENARIOS = [(s_manager_tasks, 'u-admin'), (s_manager_audit, 'u-admin'), (s_supervisor, 'u-tasks'),
             (s_staff_tasks, 'u-e1'), (s_staff_idle, 'u-e4'), (s_qr_only, 'u-qr')]


def main():
    errors = []
    for scenario, me in SCENARIOS:
        errors += run(scenario, me)
    check('no page or console errors', not errors, errors)
    failed = [n for n, ok in results if not ok]
    print(f'\n{len(results) - len(failed)}/{len(results)} browser checks passed')
    if failed:
        print('FAILED:', failed)
        sys.exit(1)


if __name__ == '__main__':
    main()
