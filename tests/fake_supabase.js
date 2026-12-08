// قاعدة بيانات وهمية داخل المتصفح لاختبار الواجهة فقط (لا تتصل بأي خادم)
(function () {
  const DB = window.__DB;
  const cmp = (a, b) => (a < b ? -1 : a > b ? 1 : 0);
  const RIYADH_MS = 3 * 3600 * 1000;
  const DAY_MS = 86400000;
  const riyadhDay = ms => new Date(ms + RIYADH_MS).toISOString().slice(0, 10);
  const hm = s => String(s || '').slice(0, 5);
  let auditSeq = 1000;

  const PERM_KEYS = ['attendance_view', 'attendance_fix', 'leave_decide', 'qr', 'tasks'];

  function validate(table, row) {
    if (table === 'employees' && Array.isArray(row.permissions) && row.permissions.some(p => !PERM_KEYS.includes(p))) {
      throw new Error('new row for relation "employees" violates check constraint "employees_permissions_valid"');
    }
    if (table === 'payroll_adjustments') {
      if (!/^\d{4}-(0[1-9]|1[0-2])$/.test(row.period)) throw new Error('new row violates check constraint "payroll_adjustments_period_check"');
      if (!['bonus', 'deduction'].includes(row.kind)) throw new Error('new row violates check constraint "payroll_adjustments_kind_check"');
      if (!(Number(row.amount) > 0)) throw new Error('new row violates check constraint "payroll_adjustments_amount_check"');
      if (String(row.note || '').length > 200) throw new Error('new row violates check constraint "payroll_adjustments_note_check"');
    }
  }

  function Query(table) {
    const st = { op: 'select', filters: [], order: null, limit: null, range: null, single: null, payload: null, conflict: null };
    const q = {
      select() { return q; },
      insert(p) { st.op = 'insert'; st.payload = p; return q; },
      upsert(p, o) { st.op = 'upsert'; st.payload = p; st.conflict = o && o.onConflict; return q; },
      update(p) { st.op = 'update'; st.payload = p; return q; },
      delete() { st.op = 'delete'; return q; },
      eq(c, v) { st.filters.push(r => String(r[c]) === String(v)); return q; },
      gte(c, v) { st.filters.push(r => r[c] >= v); return q; },
      lte(c, v) { st.filters.push(r => r[c] <= v); return q; },
      gt(c, v) { st.filters.push(r => r[c] > v); return q; },
      lt(c, v) { st.filters.push(r => r[c] < v); return q; },
      order(c, o) { (st.orders = st.orders || []).push({ c, asc: !(o && o.ascending === false) }); return q; },
      limit(n) { st.limit = n; return q; },
      range(from, to) { st.range = [from, to]; return q; },
      maybeSingle() { st.single = 'maybe'; return q; },
      single() { st.single = 'one'; return q; },
      then(res, rej) { return run().then(res, rej); },
    };
    function run() {
      try {
        // staff_public عرض يطابق ما يراه المشرف من الموظفين: الاسم والحالة فقط
        const rows = table === 'staff_public'
          ? (DB.employees || []).map(e => ({ id: e.id, full_name: e.full_name, is_active: e.is_active }))
          : (DB[table] = DB[table] || []);
        const match = r => st.filters.every(f => f(r));
        let data = null;
        if (st.op === 'select') {
          let out = rows.filter(match);
          for (const ord of (st.orders || []).slice().reverse()) out = out.slice().sort((a, b) => cmp(a[ord.c], b[ord.c]) * (ord.asc ? 1 : -1));
          if (st.range) out = out.slice(st.range[0], st.range[1] + 1);
          if (st.limit != null) out = out.slice(0, st.limit);
          data = st.single ? (out[0] ?? null) : out;
        } else if (st.op === 'insert') {
          const arr = Array.isArray(st.payload) ? st.payload : [st.payload];
          data = arr.map(p => {
            const row = { id: crypto.randomUUID(), created_at: new Date().toISOString(), ...p };
            validate(table, row);
            rows.push(row);
            if (table === 'employees') addScheduleHistory(row);   // يحاكي المشغّل sync_schedule_history
            return row;
          });
        } else if (st.op === 'upsert') {
          const arr = Array.isArray(st.payload) ? st.payload : [st.payload];
          data = arr.map(p => {
            const ex = rows.find(r => r[st.conflict] === p[st.conflict]);
            if (ex) Object.assign(ex, p); else rows.push({ id: crypto.randomUUID(), ...p });
            if (table === 'employee_pay') upsertHistory('employee_pay_history', ['employee_id', 'valid_from'], { employee_id: p.employee_id, valid_from: riyadhDay(Date.now()), monthly_salary: String(p.monthly_salary) });   // يحاكي المشغّل sync_pay_history
            return p;
          });
        } else if (st.op === 'update') {
          for (const r of rows.filter(match)) {
            if (table !== 'employees') { Object.assign(r, st.payload); continue; }
            const after = { ...r, ...st.payload };
            if (after.is_admin) after.permissions = [];   // يحاكي normalize_permissions
            validate(table, after);
            const wasMgr = !!(r.is_admin && r.is_active), staysMgr = !!(after.is_admin && after.is_active);
            const otherMgrs = rows.some(o => o !== r && o.is_admin && o.is_active);
            if (wasMgr && !staysMgr && !otherMgrs) throw new Error('لا يمكن إزالة صلاحية آخر مدير نشط أو تعطيله. عيّن مديراً آخر أولاً.');   // يحاكي keep_one_manager
            Object.assign(r, after);
          }
        } else if (st.op === 'delete') {
          const keep = rows.filter(r => !match(r));
          rows.length = 0;
          rows.push(...keep);
        }
        return Promise.resolve({ data, error: null });
      } catch (e) {
        return Promise.resolve({ data: null, error: { message: String((e && e.message) || e) } });
      }
    }
    return q;
  }

  // يحاكي الدالة الحقيقية delete_my_account: يجهّل سجل الموظف ويحذف تسجيل الدخول، ويمنع حذف المدير الوحيد
  function deleteMyAccount() {
    const uid = DB.__me || 'u-admin';
    const emps = DB.employees || [];
    const me = emps.find(e => e.user_id === uid);
    if (!uid) return { data: null, error: { message: 'يجب تسجيل الدخول أولاً' } };
    if (me) {
      const otherAdmins = emps.some(e => e.is_admin && e.is_active && e.id !== me.id);
      if (me.is_admin && me.is_active && !otherAdmins) {
        return { data: null, error: { message: 'لا يمكن حذف حساب المدير الوحيد. أضف مديراً آخر أولاً.' } };
      }
      me.user_id = null;
      me.full_name = 'حساب محذوف';
      me.email = 'deleted-' + me.id + '@deleted.invalid';
      me.is_admin = false;
      me.is_active = false;
    }
    DB.__authDeleted = true;
    return { data: null, error: null };
  }

  function auditWrite(table, rowKey, action, reason, oldRow, newRow, actorId) {
    DB.audit_log = DB.audit_log || [];
    DB.audit_log.push({
      id: ++auditSeq, changed_at: new Date().toISOString(), actor_id: actorId, table_name: table,
      row_key: rowKey, action: action, reason: reason, old_row: oldRow, new_row: newRow,
    });
  }

  // يحاكي admin_set_attendance في قاعدة البيانات بالترتيب نفسه وبرسائل الخطأ نفسها
  function adminSetAttendance(a) {
    const fail = message => ({ data: null, error: { message: message } });
    const emps = DB.employees || [];
    const actor = emps.find(e => e.user_id === (DB.__me || 'u-admin') && e.is_active);
    if (!actor || !(actor.is_admin || (actor.permissions || []).includes('attendance_fix'))) return fail('ليس لديك صلاحية لهذه العملية.');
    const emp = emps.find(e => e.id === a.p_employee_id);
    if (!emp) return fail('الموظف غير موجود');
    if (!actor.is_admin && emp.id === actor.id) return fail('لا يمكنك تعديل حضورك بنفسك، اطلب ذلك من المدير.');
    const reason = String(a.p_reason || '').trim();
    if (reason.length < 3) return fail('اكتب سبب التعديل (3 أحرف على الأقل).');
    const now = Date.now();
    if (!a.p_work_date || a.p_work_date > riyadhDay(now)) return fail('لا يمكن تسجيل حضور لتاريخ مستقبلي.');

    DB.attendance = DB.attendance || [];
    const rows = DB.attendance;
    const idx = rows.findIndex(r => r.employee_id === emp.id && r.work_date === a.p_work_date);
    const key = emp.id + '|' + a.p_work_date;

    if (!a.p_check_in && !a.p_check_out) {
      if (idx >= 0) {
        const old = rows.splice(idx, 1)[0];
        auditWrite('attendance', key, 'delete', reason, old, null, actor.id);
      }
      return { data: null, error: null };
    }
    if (!a.p_check_in) return fail('أدخل وقت الحضور قبل وقت الانصراف.');
    const inMs = Date.parse(a.p_check_in);
    if (riyadhDay(inMs) !== a.p_work_date) return fail('وقت الحضور يجب أن يقع في تاريخ السجل.');
    if (inMs > now) return fail('لا يمكن تسجيل وقت في المستقبل.');
    let outMs = null;
    if (a.p_check_out) {
      outMs = Date.parse(a.p_check_out);
      if (outMs <= inMs) return fail('وقت الانصراف يجب أن يكون بعد وقت الحضور.');
      if (outMs - inMs > 18 * 3600000) return fail('مدة الحضور لا يمكن أن تتجاوز 18 ساعة.');
      if (outMs > now) return fail('لا يمكن تسجيل وقت في المستقبل.');
    }

    const weekday = new Date(Date.parse(a.p_work_date + 'T12:00:00+03:00')).getUTCDay() || 7;
    const overnight = hm(emp.work_end) <= hm(emp.work_start);
    const startMs = Date.parse(a.p_work_date + 'T' + hm(emp.work_start) + ':00+03:00');
    const endMs = Date.parse(a.p_work_date + 'T' + hm(emp.work_end) + ':00+03:00') + (overnight ? DAY_MS : 0);
    const inStatus = !(emp.work_days || []).includes(weekday) ? 'off_day'
      : inMs > startMs + (Number(emp.grace_minutes) || 0) * 60000 ? 'late' : 'on_time';
    const outStatus = outMs === null ? null
      : inStatus === 'off_day' ? 'off_day' : outMs < endMs ? 'early' : 'on_time';

    const prev = idx >= 0 ? rows[idx] : null;
    const row = {
      id: prev ? prev.id : crypto.randomUUID(),
      employee_id: emp.id, work_date: a.p_work_date,
      check_in_at: a.p_check_in, check_in_status: inStatus, check_in_distance_m: null,
      check_out_at: a.p_check_out || null, check_out_status: outStatus, check_out_distance_m: null,
      correction_reason: reason, corrected_at: new Date().toISOString(), corrected_by: actor.id,
    };
    if (prev) {
      rows[idx] = row;
      auditWrite('attendance', key, 'update', reason, prev, row, actor.id);
    } else {
      rows.push(row);
      auditWrite('attendance', key, 'insert', reason, null, row, actor.id);
    }
    return { data: null, error: null };
  }

  // ===== سجلات الرواتب والدوام بتاريخ السريان (تحاكي effective_dating.sql) =====
  function upsertHistory(table, keyCols, row) {
    DB[table] = DB[table] || [];
    const ex = DB[table].find(r => keyCols.every(k => String(r[k]) === String(row[k])));
    if (ex) Object.assign(ex, row); else DB[table].push(row);
  }
  function addScheduleHistory(emp) {
    upsertHistory('employee_schedule_history', ['employee_id', 'valid_from'], {
      employee_id: emp.id, valid_from: riyadhDay(Date.now()), work_start: emp.work_start, work_end: emp.work_end,
      work_days: emp.work_days, grace_minutes: emp.grace_minutes,
    });
  }
  function latestValidFrom(table, employeeId) {
    return (DB[table] || []).filter(r => r.employee_id === employeeId).reduce((m, r) => (r.valid_from > m ? r.valid_from : m), '');
  }
  function historyCheck(validFrom) {
    const actor = (DB.employees || []).find(e => e.user_id === (DB.__me || 'u-admin') && e.is_admin && e.is_active);
    if (!actor) return 'هذه العملية للمدير فقط.';
    if (!validFrom || validFrom > riyadhDay(Date.now())) return 'لا يمكن أن يسري التغيير بعد اليوم.';
    return null;
  }
  // يحاكي admin_set_schedule: سطر بتاريخ السريان، والأعمدة الحالية تُحدَّث إذا كان أحدث سطر
  function adminSetSchedule(a) {
    const err = historyCheck(a.p_valid_from);
    if (err) return { data: null, error: { message: err } };
    const emp = (DB.employees || []).find(e => e.id === a.p_employee_id);
    if (!emp) return { data: null, error: { message: 'الموظف غير موجود' } };
    upsertHistory('employee_schedule_history', ['employee_id', 'valid_from'], {
      employee_id: emp.id, valid_from: a.p_valid_from, work_start: a.p_work_start, work_end: a.p_work_end,
      work_days: a.p_work_days, grace_minutes: a.p_grace_minutes,
    });
    if (latestValidFrom('employee_schedule_history', emp.id) === a.p_valid_from) {
      Object.assign(emp, { work_start: a.p_work_start, work_end: a.p_work_end, work_days: a.p_work_days, grace_minutes: a.p_grace_minutes });
    }
    return { data: null, error: null };
  }
  // يحاكي admin_set_salary
  function adminSetSalary(a) {
    const err = historyCheck(a.p_valid_from);
    if (err) return { data: null, error: { message: err } };
    const emp = (DB.employees || []).find(e => e.id === a.p_employee_id);
    if (!emp) return { data: null, error: { message: 'الموظف غير موجود' } };
    upsertHistory('employee_pay_history', ['employee_id', 'valid_from'], {
      employee_id: emp.id, valid_from: a.p_valid_from, monthly_salary: String(a.p_monthly_salary),
    });
    if (latestValidFrom('employee_pay_history', emp.id) === a.p_valid_from) {
      upsertHistory('employee_pay', ['employee_id'], { employee_id: emp.id, monthly_salary: String(a.p_monthly_salary) });
    }
    return { data: null, error: null };
  }

  // يحاكي has_permission: المدير يملك الكل، وتصحيح الحضور يتضمن عرضه، والحساب المعطّل لا يملك شيئاً
  function hasPermFake(p) {
    const me = (DB.employees || []).find(e => e.user_id === (DB.__me || 'u-admin') && e.is_active);
    if (!me) return false;
    const perms = me.permissions || [];
    return !!me.is_admin || perms.includes(p) || (p === 'attendance_view' && perms.includes('attendance_fix'));
  }

  // يحاكي claim_my_employee: يربط الحساب بالسجل الفعّال غير المربوط الذي يطابق بريده المؤكد
  function claimMyEmployeeFake() {
    const uid = DB.__me || 'u-admin';
    const linked = (DB.employees || []).find(e => e.user_id === uid);
    if (linked) return { data: linked, error: null };
    if (!DB.__meEmail || !DB.__meConfirmed) {
      return { data: null, error: { message: 'البريد الإلكتروني غير مؤكد. أكّده من الرسالة المرسلة إليك ثم سجّل الدخول.' } };
    }
    const mail = String(DB.__meEmail).trim().toLowerCase();
    const emp = (DB.employees || []).find(e => !e.user_id && e.is_active && String(e.email || '').trim().toLowerCase() === mail);
    if (!emp) return { data: null, error: null };
    emp.user_id = uid;
    return { data: emp, error: null };
  }

  // ===== المهام اليومية: تحاكي tasks.sql بالترتيب نفسه وبرسائل الخطأ نفسها =====
  const currentActor = () => (DB.employees || []).find(e => e.user_id === (DB.__me || 'u-admin') && e.is_active) || null;
  const canManageTasks = actor => !!actor && (actor.is_admin || (actor.permissions || []).includes('tasks'));
  const shiftDay = (d, n) => riyadhDay(Date.parse(d + 'T12:00:00+03:00') + n * DAY_MS);
  const taskFail = message => ({ data: null, error: { message: message } });

  // يحاكي admin_add_task: توزيع لليوم أو لأيام قادمة حتى 60 يوماً، لموظف نشط
  function adminAddTaskFake(a) {
    const actor = currentActor();
    if (!canManageTasks(actor)) return taskFail('ليس لديك صلاحية لهذه العملية.');
    const today = riyadhDay(Date.now());
    if (!a.p_work_date || a.p_work_date < today || a.p_work_date > shiftDay(today, 60)) {
      return taskFail('تاريخ المهمة يجب أن يكون اليوم أو خلال 60 يوماً قادمة.');
    }
    const title = String(a.p_title || '').trim();
    if (title.length === 0 || title.length > 200) return taskFail('عنوان المهمة مطلوب، ولا يتجاوز 200 حرف.');
    const details = String(a.p_details || '').trim() || null;
    if (details && details.length > 1000) return taskFail('تفاصيل المهمة لا تتجاوز 1000 حرف.');
    const emp = (DB.employees || []).find(e => e.id === a.p_employee_id && e.is_active);
    if (!emp) return taskFail('الموظف غير موجود أو غير فعّال.');
    DB.daily_tasks = DB.daily_tasks || [];
    const row = {
      id: crypto.randomUUID(), employee_id: emp.id, work_date: a.p_work_date, title: title, details: details,
      done_at: null, created_by: actor.user_id, created_at: new Date().toISOString(),
    };
    DB.daily_tasks.push(row);
    auditWrite('daily_tasks', row.id, 'insert', null, null, row, actor.id);
    return { data: row.id, error: null };
  }

  // يحاكي admin_delete_task: الحذف للمهمة غير المنجزة فقط
  function adminDeleteTaskFake(a) {
    const actor = currentActor();
    if (!canManageTasks(actor)) return taskFail('ليس لديك صلاحية لهذه العملية.');
    const rows = DB.daily_tasks || [];
    const idx = rows.findIndex(r => r.id === a.p_task_id && !r.done_at);
    if (idx < 0) return taskFail('لا يمكن حذف هذه المهمة (منجزة أو غير موجودة).');
    const old = rows.splice(idx, 1)[0];
    auditWrite('daily_tasks', old.id, 'delete', null, old, null, actor.id);
    return { data: null, error: null };
  }

  // يحاكي admin_set_task_done: التصحيح من المدير أو المشرف في أي يوم
  function adminSetTaskDoneFake(a) {
    const actor = currentActor();
    if (!canManageTasks(actor)) return taskFail('ليس لديك صلاحية لهذه العملية.');
    const row = (DB.daily_tasks || []).find(r => r.id === a.p_task_id);
    if (!row) return taskFail('المهمة غير موجودة.');
    const prev = { ...row };
    row.done_at = a.p_done ? (row.done_at || new Date().toISOString()) : null;
    auditWrite('daily_tasks', row.id, 'update', null, prev, { ...row }, actor.id);
    return { data: null, error: null };
  }

  // يحاكي task_set_done: الموظف يُنجز مهامه هو فقط، وفي يومها فقط
  function taskSetDoneFake(a) {
    const uid = DB.__me || 'u-admin';
    if (!uid) return taskFail('يجب تسجيل الدخول أولاً');
    const me = (DB.employees || []).find(e => e.user_id === uid && e.is_active);
    const row = me && (DB.daily_tasks || []).find(r => r.id === a.p_task_id && r.employee_id === me.id);
    if (!row) return taskFail('المهمة غير موجودة.');
    if (row.work_date !== riyadhDay(Date.now())) return taskFail('لا يمكن تعديل إلا مهام اليوم.');
    const prev = { ...row };
    row.done_at = a.p_done ? (row.done_at || new Date().toISOString()) : null;
    auditWrite('daily_tasks', row.id, 'update', null, prev, { ...row }, me.id);
    return { data: null, error: null };
  }

  const auth = {
    getUser: async () => ({ data: { user: DB.__authDeleted ? null : { id: DB.__me || 'u-admin', email: DB.__meEmail } }, error: null }),
    onAuthStateChange: () => ({ data: { subscription: { unsubscribe() {} } } }),
    signInWithPassword: async () => ({ data: {}, error: null }),
    signUp: async () => ({ data: {}, error: null }),
    signOut: async () => ({ error: null }),
    resetPasswordForEmail: async () => ({ data: {}, error: null }),
    updateUser: async () => ({ data: {}, error: null }),
  };

  const client = {
    from: table => Query(table),
    rpc: async (name, args) => {
      if (name === 'admin_current_qr') return hasPermFake('qr') ? { data: 'TESTQR', error: null } : { data: null, error: { message: 'ليس لديك صلاحية لهذه العملية.' } };
      if (name === 'delete_my_account') return deleteMyAccount();
      if (name === 'admin_set_attendance') return adminSetAttendance(args || {});
      if (name === 'admin_set_schedule') return adminSetSchedule(args || {});
      if (name === 'admin_set_salary') return adminSetSalary(args || {});
      if (name === 'claim_my_employee') return claimMyEmployeeFake();
      if (name === 'admin_add_task') return adminAddTaskFake(args || {});
      if (name === 'admin_delete_task') return adminDeleteTaskFake(args || {});
      if (name === 'admin_set_task_done') return adminSetTaskDoneFake(args || {});
      if (name === 'task_set_done') return taskSetDoneFake(args || {});
      return { data: null, error: null };
    },
    auth,
  };

  window.supabase = { createClient: () => client };
})();
