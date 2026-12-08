"""اختبار تغييرات الرواتب والدوام بتاريخ السريان من الواجهة (متصفح حقيقي وقاعدة وهمية داخل الصفحة).
يغطي: حفظ راتب بتاريخ ماضٍ، وتوزيع الشهر بين الراتب القديم والجديد، ورفض تاريخ السريان المستقبلي،
وتغيير الدوام من نموذج الموظف، وعدم كتابة سطر دوام عند حفظ موظف بلا تغيير.
يفترض أن اليوم في ديسمبر 2026 أو بعده، لأن بيانات الحضور في الاختبار مُعبأة لكل أيام الشهر.
"""
import json
import os
import sys
from datetime import date, datetime, timedelta, timezone
from decimal import ROUND_HALF_UP, Decimal

from playwright.sync_api import sync_playwright

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dom_test as T  # noqa: E402  (نفس البيانات والمساعدات ومسار التطبيق)

RIYADH = timezone(timedelta(hours=3))
TODAY = datetime.now(RIYADH).date()
assert TODAY >= date(2026, 12, 1), 'يحتاج الاختبار إلى أن يكون اليوم في ديسمبر 2026 أو بعده'

# يوم السريان في منتصف الشهر: 16 إن كان اليوم بعده، وإلا اليوم نفسه (لا يُسمح بتاريخ مستقبلي)
MID = 16 if TODAY >= date(2026, 12, 16) else TODAY.day
MID_ISO = f'2026-12-{MID:02d}'
CENT = Decimal('0.01')


def q2(x):
    return Decimal(x).quantize(CENT, rounding=ROUND_HALF_UP)


# شهر من 31 يوماً: الأيام قبل MID بالراتب القديم (3000) ومن MID بالجديد (3300)، والراتب ÷ أيام الشهر
E1_BASE = q2((Decimal(3000) * (MID - 1) + Decimal(3300) * (32 - MID)) / Decimal(31))
# تأخير 55 دقيقة في كل يوم من MID (بدء 07:00 وسماح 5 دقائق، والوردية 13 ساعة)، والخصم = الراتب ÷ 30 ÷ الدقائق
E2_LATE = q2(Decimal(32 - MID) * 55 * Decimal(2600) / Decimal(30 * 780))
E2_NET = q2(Decimal(2600) - E2_LATE)

results = []

WAIT_CELL_JS = r"""([name, idx, expected]) => {
  const rows = [...document.querySelectorAll('#payBody tr')];
  const r = rows.find(tr => (tr.querySelector('td')?.textContent || '').includes(name));
  if (!r) return false;
  const td = r.querySelectorAll('td')[idx];
  return !!td && td.innerText.replace(/[\u200e\u200f\u061c]/g, '').trim() === expected;
}"""


def check(name, cond, detail=''):
    results.append((name, bool(cond)))
    print(('PASS ' if cond else 'FAIL ') + name + ('' if cond or not detail else '  -> ' + str(detail)))


def main():
    errors = []
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True, **T.CHROME, args=['--no-sandbox'])
        ctx = browser.new_context(service_workers='block', viewport={'width': 1280, 'height': 900})
        ctx.route('**/*', T.handle_route)
        ctx.add_init_script('window.__DB = ' + json.dumps(T.with_history(T.SEED), ensure_ascii=False) + ';\n' + T.SPY)
        page = ctx.new_page()
        page.on('pageerror', lambda e: errors.append('pageerror: ' + str(e)))
        page.on('console', lambda m: errors.append('console: ' + m.text)
                if m.type == 'error' and 'Failed to load resource' not in m.text else None)
        page.on('dialog', lambda d: d.accept())
        page.goto(T.ORIGIN + '?lang=ar')
        page.wait_for_selector('#adminView:not(.hidden)', timeout=20000)
        page.evaluate("() => { document.getElementById('payMonth').value = '2026-12'; }")
        page.click(".tabs button[data-tab='payroll']")
        page.wait_for_function("() => document.querySelectorAll('#payBody tr').length >= 4", timeout=15000)

        def fm(n):
            return page.evaluate(T.FMT_JS, n)

        def clear_msg():
            page.evaluate("() => { document.getElementById('msg').textContent = ''; }")

        def wait_cell(name, idx, expected, label):
            try:
                page.wait_for_function(WAIT_CELL_JS, arg=[name, idx, expected], timeout=10000)
                ok = True
            except Exception:
                ok = False
            check(label, ok, page.evaluate(T.ROW_JS, name))

        def wait_msg(text, label):
            try:
                page.wait_for_function("(t) => (document.getElementById('msg').textContent || '').includes(t)",
                                       arg=text, timeout=10000)
                ok = True
            except Exception:
                ok = False
            check(label, ok, page.evaluate("() => document.getElementById('msg').textContent"))

        # 1) راتب يسري من 1 ديسمبر: يُكتب سطر تاريخ جديد، والشهر كله بالراتب الجديد
        page.fill('#payEffFrom', '2026-12-01')
        page.fill('.salaryInp[data-emp="e2"]', '2600')
        clear_msg()
        page.click('#paySaveBtn')
        wait_cell('سارة', 14, fm(float(2600)), 'salary saved from 1 Dec gives e2 net 2600 for the month')
        pay_hist = page.evaluate("() => window.__DB.employee_pay_history.filter(r => r.employee_id === 'e2')"
                                 ".map(r => [r.valid_from, Number(r.monthly_salary)])")
        check('e2 salary history keeps the old row and adds the new one',
              sorted(pay_hist) == [['2020-01-01', 2400], ['2026-12-01', 2600]], pay_hist)
        mirror = page.evaluate("() => Number(window.__DB.employee_pay.find(r => r.employee_id === 'e2').monthly_salary)")
        check('employee_pay mirror holds the latest salary', mirror == 2600, mirror)

        # 2) راتب يسري من منتصف الشهر: الأيام قبله بالقديم وبعده بالجديد، ولا يُعاد حفظ راتب لم يتغير
        page.fill('#payEffFrom', MID_ISO)
        page.fill('.salaryInp[data-emp="e1"]', '3300')
        clear_msg()
        page.click('#paySaveBtn')
        wait_cell('صهيب عمر', 14, fm(float(E1_BASE)),
                  f'raise from {MID_ISO}: the month is split between the old and the new salary')
        shown = page.input_value('.salaryInp[data-emp="e1"]')
        check('input shows the salary in effect at month end', shown == '3300', shown)
        e2_rows = page.evaluate("() => window.__DB.employee_pay_history.filter(r => r.employee_id === 'e2').length")
        check('unchanged salary of e2 is not saved again', e2_rows == 2, e2_rows)

        # 3) تاريخ سريان في المستقبل: يُرفض برسالة ولا يُكتب شيء
        page.fill('#payEffFrom', '2099-01-01')
        page.fill('.salaryInp[data-emp="e2"]', '2700')
        clear_msg()
        page.click('#paySaveBtn')
        wait_msg('لا يمكن أن يسري التغيير بعد اليوم', 'future salary date is refused with a message')
        future_pay = page.evaluate("() => window.__DB.employee_pay_history.filter(r => r.valid_from === '2099-01-01').length")
        check('nothing is saved for the future salary date', future_pay == 0, future_pay)
        page.fill('.salaryInp[data-emp="e2"]', '2600')

        # 4) تغيير الدوام من نموذج الموظف بتاريخ ماضٍ: يُكتب سطر دوام، ويتغير التأخير من ذلك اليوم فقط
        page.click(".tabs button[data-tab='employees']")
        page.click("button[onclick=\"editEmployee('e2')\"]")
        page.wait_for_selector('#empEffWrap:not(.hidden)', timeout=10000)
        page.fill('#empEffFrom', MID_ISO)
        page.fill('#empStart', '07:00')
        clear_msg()
        page.click('#saveEmpBtn')
        page.wait_for_function("() => window.__DB.employee_schedule_history.some(r => r.employee_id === 'e2'"
                               " && r.work_start === '07:00')", timeout=10000)
        sched_hist = page.evaluate("() => window.__DB.employee_schedule_history.filter(r => r.employee_id === 'e2')"
                                   ".map(r => [r.valid_from, r.work_start.slice(0, 5)])")
        check('schedule change adds a row from the chosen date and keeps the old one',
              sorted(sched_hist) == [['2020-01-01', '08:00'], [MID_ISO, '07:00']], sched_hist)
        current_start = page.evaluate("() => window.__DB.employees.find(e => e.id === 'e2').work_start.slice(0, 5)")
        check('current schedule of e2 follows the latest row', current_start == '07:00', current_start)
        page.click(".tabs button[data-tab='payroll']")
        page.click('#payCalcBtn')
        wait_cell('سارة', 14, fm(float(E2_NET)),
                  f'late arrivals are counted only from {MID_ISO} under the new start')

        # 5) تغيير دوام بتاريخ مستقبلي: يُرفض برسالة ولا يُكتب سطر
        page.click(".tabs button[data-tab='employees']")
        page.click("button[onclick=\"editEmployee('e2')\"]")
        page.wait_for_selector('#empEffWrap:not(.hidden)', timeout=10000)
        page.fill('#empEffFrom', '2099-01-01')
        page.fill('#empStart', '06:00')
        clear_msg()
        page.click('#saveEmpBtn')
        wait_msg('لا يمكن أن يسري التغيير بعد اليوم', 'future schedule date is refused with a message')
        future_sched = page.evaluate("() => window.__DB.employee_schedule_history.filter(r => r.valid_from === '2099-01-01').length")
        check('no schedule row is written for the future date', future_sched == 0, future_sched)

        # 6) حفظ موظف بلا تغيير في الدوام لا يكتب سطراً جديداً في سجل الدوام
        page.click("button[onclick=\"editEmployee('e1')\"]")
        page.wait_for_selector('#empEffWrap:not(.hidden)', timeout=10000)
        clear_msg()
        page.click('#saveEmpBtn')
        wait_msg('تم حفظ بيانات الموظف', 'saving e1 without a schedule change succeeds')
        e1_sched = page.evaluate("() => window.__DB.employee_schedule_history.filter(r => r.employee_id === 'e1').length")
        check('saving without a schedule change adds no schedule row', e1_sched == 1, e1_sched)

        # 7) لا أخطاء برمجية في الصفحة
        check('no page or console errors', not errors, errors)
        browser.close()

    failed = [n for n, ok in results if not ok]
    print(f'\n{len(results) - len(failed)}/{len(results)} browser checks passed')
    if failed:
        print('FAILED:', failed)
        sys.exit(1)


if __name__ == '__main__':
    main()
