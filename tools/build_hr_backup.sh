#!/usr/bin/env bash
set -euo pipefail

set -a
source .env
set +a

ORACLE_CONTAINER="${ORACLE_CONTAINER:-oracle-xe}"
PDB_SERVICE="${PDB_SERVICE:-XEPDB1}"

SYSTEM_PASSWORD="${SYSTEM_PASSWORD:-OraclePwd123!}"
SYS_PASSWORD="${SYS_PASSWORD:-OraclePwd123!}"  # hr_main.sql pede a senha do SYS
HR_PASSWORD="${HR_PASSWORD:-HrPwd123}"

DEFAULT_TABLESPACE="${DEFAULT_TABLESPACE:-USERS}"
TEMP_TABLESPACE="${TEMP_TABLESPACE:-TEMP}"

SAMPLES_ROOT="${SAMPLES_ROOT:-/dpdump/db-sample-schemas-19c}"
HR_DIR="${HR_DIR:-${SAMPLES_ROOT}/human_resources}"
LOG_DIR="${LOG_DIR:-/dpdump/sample-logs}"

DPDIR_NAME="${DPDIR_NAME:-DPDIR}"
DPDIR_PATH="${DPDIR_PATH:-/dpdump}"

OUT_DMP="${OUT_DMP:-backup.dmp}"
OUT_LOG="${OUT_LOG:-backup_exp.log}"

die(){ echo "ERROR: $*" >&2; exit 1; }

echo "==> Checking files inside container..."
docker exec -i "$ORACLE_CONTAINER" bash -lc "test -f '$HR_DIR/hr_main.sql'" \
  || die "Missing $HR_DIR/hr_main.sql"

docker exec -i "$ORACLE_CONTAINER" bash -lc "mkdir -p '$LOG_DIR'"

echo "==> Fixing __SUB__CWD__ placeholder and hr_popul name..."
docker exec -i "$ORACLE_CONTAINER" bash -lc "
set -e
cd '$HR_DIR'

# If hr_popul.sql is missing but hr_popul.sq exists, create a copy with .sql extension
if [ ! -f hr_popul.sql ] && [ -f hr_popul.sq ]; then
  cp -f hr_popul.sq hr_popul.sql
fi

# Create a fixed copy of hr_main.sql so we don't modify the original
cp -f hr_main.sql hr_main.fixed.sql

# Replace the placeholder with the real root path of sample schemas
# __SUB__CWD__ should become: /dpdump/db-sample-schemas-19c
sed -i 's#__SUB__CWD__#${SAMPLES_ROOT}#g' hr_main.fixed.sql

# Quick sanity: show one referenced file path after substitution
grep -n \"human_resources/hr_cre.sql\" -n hr_main.fixed.sql || true
"

echo "==> Ensuring Data Pump DIRECTORY ${DPDIR_NAME} exists in ${PDB_SERVICE}..."
docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s system/\"$SYSTEM_PASSWORD\"@$PDB_SERVICE <<SQL
WHENEVER SQLERROR EXIT FAILURE
ALTER SESSION SET CONTAINER=$PDB_SERVICE;
CREATE OR REPLACE DIRECTORY $DPDIR_NAME AS '$DPDIR_PATH';
EXIT
SQL"

echo "==> Installing HR schema using hr_main.fixed.sql (6 params)..."
# Pass passwords quoted for SQL (handles ! and other special chars)
HR_PASSWORD_SQL=\"\\\"${HR_PASSWORD}\\\"\"
SYS_PASSWORD_SQL=\"\\\"${SYS_PASSWORD}\\\"\"
LOG_PATH=\"${LOG_DIR%/}/\"
CONNECT_STRING=\"localhost:1521/${PDB_SERVICE}\"

docker exec -i "$ORACLE_CONTAINER" bash -lc "
set -e
cd '$HR_DIR'
sqlplus -s system/\"$SYSTEM_PASSWORD\"@$PDB_SERVICE @hr_main.fixed.sql \
  $HR_PASSWORD_SQL \
  '$DEFAULT_TABLESPACE' \
  '$TEMP_TABLESPACE' \
  $SYS_PASSWORD_SQL \
  '$LOG_PATH' \
  '$CONNECT_STRING'
"

echo "==> Exporting HR schema to ${DPDIR_PATH}/${OUT_DMP} ..."
docker exec -i "$ORACLE_CONTAINER" bash -lc "rm -f '$DPDIR_PATH/$OUT_DMP' '$DPDIR_PATH/$OUT_LOG' || true"

docker exec -i "$ORACLE_CONTAINER" bash -lc "expdp system/\"$SYSTEM_PASSWORD\"@$PDB_SERVICE \
  DIRECTORY=$DPDIR_NAME \
  DUMPFILE=$OUT_DMP \
  LOGFILE=$OUT_LOG \
  SCHEMAS=HR"

echo "==> Done. Files:"
docker exec -i "$ORACLE_CONTAINER" bash -lc "ls -lah '$DPDIR_PATH/$OUT_DMP' '$DPDIR_PATH/$OUT_LOG' || true"
echo "==> Host output should be available at: ./dpdump/${OUT_DMP}"