// فحص محلي فقط: صياغة السكربت، اكتمال الترجمات، وصحة حسابات الرواتب.
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const assert = require('assert');

const html = fs.readFileSync(path.join(__dirname, '..', 'index.html'), 'utf8');
let failures = 0;
const check = (name, fn) => {
  try { fn(); console.log('PASS', name); }
  catch (e) { failures++; console.log('FAIL', name, '-', e.message); }
};

// 1) صياغة السكربت الكلاسيكي (بدون تنفيذه)
check('inline script parses', () => {
  const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(m => m[1]);
  assert.strictEqual(scripts.length, 1, 'expected exactly one classic inline script');
  new vm.Script(scripts[0], { filename: 'inline.js' });
});

// 2) الترجمات: كل مفتاح له ar/en/bn/hi غير فارغة، ولا تكرار في المفاتيح
const strStart = html.indexOf('const STR = {');
const strEnd = html.indexOf('// قواعد تحويل رسائل الخادم');
const strBlock = html.slice(strStart, strEnd);
const strObject = strBlock.replace('const STR = ', '').replace(/;\s*$/, '');
const STR = vm.runInNewContext('(' + strObject + ')', {}, { filename: 'str.js' });
check('every STR entry has ar/en/bn/hi', () => {
  for (const [k, v] of Object.entries(STR)) {
    for (const l of ['ar', 'en', 'bn', 'hi']) {
      assert.ok(typeof v[l] === 'string' && v[l].trim().length > 0, `${k}.${l} is empty`);
    }
  }
});
check('no duplicate STR keys', () => {
  const keys = [...strBlock.matchAll(/^\s{2}(\w+): \{ ar:/gm)].map(m => m[1]);
  const seen = new Set(), dup = keys.filter(k => (seen.has(k) ? true : (seen.add(k), false)));
  assert.deepStrictEqual(dup, []);
});
check('every t("key") and data-i18n key exists', () => {
  const used = new Set([
    ...[...html.matchAll(/\bt\(\s*'(\w+)'/g)].map(m => m[1]),
    ...[...html.matchAll(/data-i18n="(\w+)"/g)].map(m => m[1]),
    // مفاتيح تُمرَّر عبر مصفوفات أو خرائط
    'thName', 'thSalary', 'thWorkDays', 'thPresent', 'thAbsent', 'thLeave', 'thLateCount',
    'thLateMin', 'thNoOut', 'thBase', 'thAbsDed', 'thLateDed', 'thNet',
    'leave_pending', 'leave_approved', 'leave_rejected',
    // خرائط سجل التغييرات (مفاتيح تُقرأ من AUDIT_TABLE_KEY وAUDIT_ACTION_KEY وAUDIT_FIELD)
    'auditTbl_employees', 'auditTbl_attendance', 'auditTbl_leave_requests', 'auditTbl_employee_pay',
    'auditTbl_payroll_adjustments', 'auditTbl_settings', 'audit_insert', 'audit_update', 'audit_delete',
    'attIn', 'attOut', 'thSalary', 'thStatus', 'payMonth', 'adjType', 'adjAmount', 'adjNote', 'leaveFrom',
    'leaveTo', 'thReason', 'startLabel', 'endLabel', 'graceLabel', 'daysLabel', 'activeLabel', 'adminLabel',
    'setNameLabel', 'latLabel', 'lngLabel', 'radiusLabel', 'accLabel', 'managerEmailLabel',
    'auditTbl_employee_pay_history', 'auditTbl_employee_schedule_history', 'effFrom', 'effHint', 'err_eff_future',
  ]);
  const missing = [...used].filter(k => !(k in STR) && !k.startsWith('day') && !k.startsWith('st_') && !k.startsWith('err_') );
  assert.deepStrictEqual(missing, []);
  const missingErr = [...used].filter(k => k.startsWith('err_') && !(k in STR));
  assert.deepStrictEqual(missingErr, []);
});

// 3) حسابات الرواتب: نأخذ الدوال من الكتلة المحددة بالعلامات
const region = html.slice(html.indexOf('/* PAYROLL:BEGIN */'), html.indexOf('/* PAYROLL:END */'));
const P = vm.runInNewContext(region + '\n({ computeEmployeeMonth, scheduleAt, salaryAt, addDays, isoDayOf, riyadhAt, toRiyadhDate, shiftHours, daysBetween, PAY_DAYS, r2 });', {});
const MS = '2026-12-01', ME = '2026-12-31';
const iso = (d, hm) => `${d}T${hm}:00+03:00`;
const AFTER = Date.parse('2027-01-01T00:00:00+03:00');
const emp = (o = {}) => ({ id: 'a', full_name: 'A', is_active: true, work_start: '08:00:00', work_end: '20:00:00',
  work_days: [1, 2, 3, 4, 5, 6, 7], grace_minutes: 5, created_at: '2026-01-01T00:00:00+03:00', ...o });
const rec = (d, inHm, outHm) => ({ work_date: d, check_in_at: iso(d, inHm), check_out_at: outHm ? iso(d, outHm) : null });
const compute = (e, recs, leaves, salary, now = AFTER) => P.computeEmployeeMonth(e, recs, leaves, salary, MS, ME, now);

check('shiftHours day and overnight', () => {
  assert.strictEqual(P.shiftHours('08:00:00', '20:00:00'), 12);
  assert.strictEqual(P.shiftHours('20:00:00', '08:00:00'), 12);
});
check('riyadh time and date helpers', () => {
  assert.strictEqual(P.riyadhAt('2026-12-01', '08:00:00'), Date.parse('2026-12-01T08:00:00+03:00'));
  assert.strictEqual(P.toRiyadhDate('2026-11-30T21:30:00Z'), '2026-12-01');
  assert.strictEqual(P.addDays('2026-12-31', 1), '2027-01-01');
  assert.strictEqual(P.daysBetween('2026-12-04', '2026-12-05'), 2);
  assert.strictEqual(P.daysBetween('2026-12-01', '2026-12-31'), 31);
});

check('A: late, missing checkout, absence, approved leave', () => {
  const r = compute(emp(), [rec('2026-12-01', '08:03', '20:00'), rec('2026-12-02', '08:12', '20:00'), rec('2026-12-06', '08:00', null)],
    [{ start_date: '2026-12-04', end_date: '2026-12-05' }], 3000);
  assert.strictEqual(r.scheduled, 31);
  assert.strictEqual(r.present, 3);
  assert.strictEqual(r.leave, 2);
  assert.strictEqual(r.absent, 26);
  assert.strictEqual(r.lateCount, 1);
  assert.strictEqual(r.lateMinutes, 7);
  assert.strictEqual(r.missingOut, 1);
  assert.strictEqual(r.absenceDed, 2600);
  assert.strictEqual(r.lateDed, 0.97);
  assert.strictEqual(r.base, 3000);
  assert.strictEqual(r.net, 399.03);
});

check('grace boundary: 08:05 on time, 08:05:30 counts as 1 minute', () => {
  const on = compute(emp(), [rec('2026-12-03', '08:05', '20:00')], [], 3000);
  assert.strictEqual(on.lateCount, 0);
  const just = compute(emp(), [{ work_date: '2026-12-03', check_in_at: '2026-12-03T08:05:30+03:00', check_out_at: null }], [], 3000);
  assert.strictEqual(just.lateCount, 1);
  assert.strictEqual(just.lateMinutes, 1);
});

check('B: overnight shift, shift still running at the end of the month is skipped', () => {
  const now = Date.parse('2026-12-31T23:59:00+03:00');
  const r = compute(emp({ work_start: '20:00:00', work_end: '08:00:00' }), [rec('2026-12-10', '19:58', null)], [], 3000, now);
  assert.strictEqual(r.scheduled, 30);
  assert.strictEqual(r.present, 1);
  assert.strictEqual(r.absent, 29);
  assert.strictEqual(r.net, 100);
});

check('C: month in progress ignores future days', () => {
  const now = Date.parse('2026-12-10T12:00:00+03:00');
  const r = compute(emp(), [rec('2026-12-01', '08:03', '20:00'), rec('2026-12-02', '08:12', '20:00'), rec('2026-12-06', '08:00', null)],
    [{ start_date: '2026-12-04', end_date: '2026-12-05' }], 3000, now);
  assert.strictEqual(r.scheduled, 9);
  assert.strictEqual(r.absent, 4);
});

check('D: hired mid-month pays pro rata, base is 17/31', () => {
  const e = emp({ created_at: '2026-12-15T10:00:00+03:00' });
  const recs = [];
  for (let d = 15; d <= 31; d++) recs.push(rec(`2026-12-${String(d).padStart(2, '0')}`, '08:02', '20:00'));
  const r = compute(e, recs, [], 3100);
  assert.strictEqual(r.scheduled, 17);
  assert.strictEqual(r.absent, 0);
  assert.strictEqual(r.base, 1700);
  assert.strictEqual(r.net, 1700);
});

check('E: a single day lateness deduction is capped at one day, net never negative', () => {
  const r = compute(emp(), [rec('2026-12-03', '20:30', null)], [], 3000);
  assert.strictEqual(r.lateCount, 1);
  assert.strictEqual(r.lateMinutes, 745);
  assert.strictEqual(r.lateDed, 100);
  assert.strictEqual(r.absent, 30);
  assert.strictEqual(r.net, 0);
});

check('F: inactive employee is not charged absence', () => {
  const r = compute(emp({ is_active: false }), [], [], 3000);
  assert.strictEqual(r.absent, 0);
  assert.strictEqual(r.absenceDed, 0);
  assert.strictEqual(r.net, 3000);
});

check('G: only Mondays are scheduled', () => {
  const r = compute(emp({ work_days: [1] }), [], [], 3000);
  let mondays = 0;
  for (let d = 1; d <= 31; d++) if (new Date(Date.UTC(2026, 11, d)).getUTCDay() === 1) mondays++;
  assert.strictEqual(r.scheduled, mondays);
  assert.strictEqual(r.absenceDed, P.r2(mondays * 100));
});


check('H: bonus and extra deduction (DB strings), net includes both', () => {
  const recs = [];
  for (let d = 1; d <= 31; d++) recs.push(rec(`2026-12-${String(d).padStart(2, '0')}`, '08:00', '20:00'));
  const adj = [{ kind: 'bonus', amount: '200.00' }, { kind: 'deduction', amount: '50.00' }];
  const r = P.computeEmployeeMonth(emp(), recs, [], 3000, MS, ME, AFTER, adj);
  assert.strictEqual(r.absent, 0);
  assert.strictEqual(r.lateDed, 0);
  assert.strictEqual(r.bonus, 200);
  assert.strictEqual(r.extraDed, 50);
  assert.strictEqual(r.net, 3150);
  assert.strictEqual(r.excessDed, 0);
});

check('I: deductions above what is due give net 0 and report the excess', () => {
  const recs = [];
  for (let d = 1; d <= 31; d++) recs.push(rec(`2026-12-${String(d).padStart(2, '0')}`, '08:00', '20:00'));
  const r = P.computeEmployeeMonth(emp(), recs, [], 3000, MS, ME, AFTER, [{ kind: 'deduction', amount: 5000 }]);
  assert.strictEqual(r.net, 0);
  assert.strictEqual(r.excessDed, 2000);
  assert.strictEqual(r.extraDed, 5000);
});

check('J: bonus is added on top of absence and lateness deductions (case A + 100)', () => {
  const recs = [rec('2026-12-01', '08:03', '20:00'), rec('2026-12-02', '08:12', '20:00'), rec('2026-12-06', '08:00', null)];
  const r = P.computeEmployeeMonth(emp(), recs, [{ start_date: '2026-12-04', end_date: '2026-12-05' }], 3000, MS, ME, AFTER, [{ kind: 'bonus', amount: 100 }]);
  assert.strictEqual(r.absenceDed, 2600);
  assert.strictEqual(r.lateDed, 0.97);
  assert.strictEqual(r.bonus, 100);
  assert.strictEqual(r.net, 499.03);
  assert.strictEqual(r.excessDed, 0);
});

check('M1: salary raised on the 15th: each day uses the salary in effect that day (base 3164.52)', () => {
  const recs = [];
  for (let d = 1; d <= 31; d++) recs.push(rec(`2026-12-${String(d).padStart(2, '0')}`, '08:00', '20:00'));
  const history = { pay: [{ valid_from: '2026-12-01', monthly_salary: '3000.00' }, { valid_from: '2026-12-15', monthly_salary: '3300.00' }],
                    sched: [] };
  const r = P.computeEmployeeMonth(emp(), recs, [], 3300, MS, ME, AFTER, [], history);
  assert.strictEqual(r.absent, 0);
  assert.strictEqual(r.base, 3164.52);   // 14 days at 3000 + 17 days at 3300, out of 31
  assert.strictEqual(r.net, 3164.52);
});

check('M2: schedule changed on the 10th: days before use Mondays only, days after use all week', () => {
  const history = { pay: [], sched: [
    { valid_from: '2026-12-01', work_start: '08:00:00', work_end: '20:00:00', work_days: [1], grace_minutes: 5 },
    { valid_from: '2026-12-10', work_start: '08:00:00', work_end: '20:00:00', work_days: [1, 2, 3, 4, 5, 6, 7], grace_minutes: 5 }] };
  let expected = 0;
  for (let d = 1; d <= 31; d++) {
    const isMonday = new Date(Date.UTC(2026, 11, d)).getUTCDay() === 1;
    if (d < 10 ? isMonday : true) expected++;
  }
  const r = P.computeEmployeeMonth(emp(), [], [], 3000, MS, ME, AFTER, [], history);
  assert.strictEqual(r.scheduled, expected);
  assert.strictEqual(r.absent, expected);
  assert.strictEqual(r.absenceDed, P.r2(expected * 100));
});

check('M3: lookups use the row in effect, the first row before the history starts, and no row means no salary', () => {
  const rows = [{ valid_from: '2026-03-01', monthly_salary: '1000' }, { valid_from: '2026-06-01', monthly_salary: '2000' }];
  assert.strictEqual(P.salaryAt(rows, '2026-05-31'), 1000);
  assert.strictEqual(P.salaryAt(rows, '2026-06-01'), 2000);
  assert.strictEqual(P.salaryAt(rows, '2026-01-01'), 1000);
  assert.strictEqual(P.salaryAt([], '2026-01-01'), null);
  assert.strictEqual(P.scheduleAt(rows, '2026-01-01').valid_from, '2026-03-01');
});

check('K: every $("id") and getElementById("id") used by the script exists in the markup', () => {
  const used = new Set([
    ...[...html.matchAll(/\$\('([\w-]+)'\)/g)].map(m => m[1]),
    ...[...html.matchAll(/getElementById\('([\w-]+)'\)/g)].map(m => m[1]),
  ]);
  const defined = new Set([...html.matchAll(/\bid="([\w-]+)"/g)].map(m => m[1]));
  const missing = [...used].filter(id => !defined.has(id));
  assert.deepStrictEqual(missing, []);
});

check('L: translations use the same placeholders in all four languages', () => {
  for (const [k, v] of Object.entries(STR)) {
    const sets = ['ar', 'en', 'bn', 'hi'].map(l =>
      JSON.stringify([...new Set([...v[l].matchAll(/\{(\w+)\}/g)].map(m => m[1]))].sort()));
    assert.ok(sets.every(s => s === sets[0]), `${k}: placeholders differ ${sets.join(' vs ')}`);
  }
});

console.log(failures ? `\n${failures} check(s) FAILED` : '\nALL CHECKS PASSED');
process.exit(failures ? 1 : 0);
