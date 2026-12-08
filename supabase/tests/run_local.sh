#!/usr/bin/env bash
# يبني قاعدة اختبار نظيفة من ملفات supabase/ بالترتيب نفسه، ثم يشغّل اختبارات SQL ويفشل عند أي فحص خاطئ.
# للتشغيل المحلي فقط: خادم PostgreSQL 16 يعمل على المقبس /tmp والمنفذ 5433 (غيّر PGHOST و PGPORT عند الحاجة).
# السكربت يحذف قاعدة الاختبار (ATTN_TEST_DB، الافتراضي attn) ويعيد إنشاءها، ولذلك يرفض أي مضيف بعيد.
# الاستخدام: supabase/tests/run_local.sh [ملف_اختبار.sql ...]   (بلا معاملات: كل *_test.sql في هذا المجلد)
set -eo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
PGHOST="${PGHOST:-/tmp}"
PGPORT="${PGPORT:-5433}"
PGUSER="${PGUSER:-postgres}"
DB="${ATTN_TEST_DB:-attn}"
LOG_DIR="${LOG_DIR:-$(mktemp -d)}"

case "$PGHOST" in
  /*|localhost|127.0.0.1) ;;
  *) echo "رفض التشغيل: هذا السكربت للخادم المحلي فقط (PGHOST=$PGHOST)" >&2; exit 1 ;;
esac
if [[ ! "$DB" =~ ^[a-z_][a-z0-9_]*$ ]]; then
  echo "اسم قاعدة غير صالح: $DB" >&2
  exit 1
fi

PSQL=(psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -v ON_ERROR_STOP=1 -q)

# 1) قاعدة نظيفة مع محاكاة الحد الأدنى من Supabase (الأدوار ومخطط auth ودالة auth.uid)
"${PSQL[@]}" -d postgres -c "drop database if exists $DB" -c "create database $DB" >/dev/null
"${PSQL[@]}" -d postgres -c "alter database $DB set search_path = public, extensions" >/dev/null
"${PSQL[@]}" -d "$DB" -f "$HERE/bootstrap.sql" >/dev/null

# 2) ملفات المخطط بالترتيب الذي يُطبَّق به على Supabase
MIGRATIONS=(schema.sql payroll_leave.sql payroll_adjustments.sql account_deletion.sql admin_tools.sql effective_dating.sql permissions.sql static_qr.sql claim_employee.sql tasks.sql)
for f in "${MIGRATIONS[@]}"; do
  echo "== migrate $f"
  if ! "${PSQL[@]}" -d "$DB" -f "$REPO/supabase/$f" > "$LOG_DIR/migrate_$f.log" 2>&1; then
    echo "MIGRATION FAILED: $f" >&2
    tail -n 15 "$LOG_DIR/migrate_$f.log" >&2
    exit 1
  fi
done

# 3) الاختبارات: كل ملف يلغي معاملته بنفسه في النهاية عمداً (raise exception)، فيُعدّ الاختبار ناجحاً إذا
#    اكتمل (ظهرت رسالة الإلغاء) ولم يظهر فحص بالقيمة false
if [ "$#" -gt 0 ]; then
  TESTS=()
  for arg in "$@"; do TESTS+=("$(basename "$arg")"); done
else
  shopt -s nullglob
  TESTS=()
  for f in "$HERE"/*_test.sql; do TESTS+=("$(basename "$f")"); done
  shopt -u nullglob
fi
if [ "${#TESTS[@]}" -eq 0 ]; then
  echo "لا توجد ملفات اختبار" >&2
  exit 1
fi

status=0
for name in "${TESTS[@]}"; do
  log="$LOG_DIR/test_$name.log"
  echo "== test $name"
  "${PSQL[@]}" -d "$DB" -f "$HERE/$name" > "$log" 2>&1 || true
  grep -E "^[A-Z][0-9]+ |ERROR:" "$log" | sed 's/^/   /' || true
  if grep -q "=false" "$log"; then
    echo "   FAILED: فحص بالقيمة false" >&2
    status=1
  fi
  if ! grep -q "(لم يُحفظ شيء)" "$log"; then
    echo "   FAILED: الاختبار لم يكتمل" >&2
    tail -n 20 "$log" | sed 's/^/   /' >&2
    status=1
  fi
done

echo "logs: $LOG_DIR"
exit "$status"
