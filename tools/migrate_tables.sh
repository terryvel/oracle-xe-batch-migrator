#!/usr/bin/env bash
set -euo pipefail

set -a
[ -f .env ] && source .env
set +a

# ----------------------------
# Usage
# ----------------------------
if [[ $# -lt 1 ]]; then
  echo "Usage: $0 SCHEMA.TABLE [SCHEMA.TABLE2 ...]" >&2
  echo "Example: $0 HR.COUNTRIES HR.EMPLOYEES" >&2
  exit 1
fi

# ----------------------------
# Config (override via env)
# ----------------------------
ORACLE_CONTAINER="${ORACLE_CONTAINER:-oracle-xe}"
PG_CONTAINER="${PG_CONTAINER:-pg}"
ORA2PG_CONTAINER="${ORA2PG_CONTAINER:-ora2pg}"

# Oracle
ORACLE_PASSWORD="${ORACLE_PASSWORD:-OraclePwd123!}"
ORACLE_SERVICE="${ORACLE_SERVICE:-XEPDB1}"
ORACLE_CONNECT="system/\"${ORACLE_PASSWORD}\"@${ORACLE_SERVICE}"
DPDIR="${DPDIR:-DPDIR}"
DUMPFILE="${DUMPFILE:-backup.dmp}"

# Postgres
POSTGRES_DB="${POSTGRES_DB:-targetdb}"
POSTGRES_USER="${POSTGRES_USER:-pguser}"

# Ora2Pg credentials
ORA2PG_ORACLE_USER="${ORA2PG_ORACLE_USER:-system}"
ORA2PG_ORACLE_PWD="${ORA2PG_ORACLE_PWD:-OraclePwd123!}"

ORA2PG_PG_USER="${ORA2PG_PG_USER:-pguser}"
ORA2PG_PG_PWD="${ORA2PG_PG_PWD:-pgpwd123!}"

OUT_DIR="${OUT_DIR:-/out}"   # inside ora2pg container
OUT_PREFIX="${OUT_PREFIX:-migrate}"

# Postgres Version (to avoid ora2pg warning)
PG_VERSION="${PG_VERSION:-16}"

# 0) Setup DPDIR once
# ----------------------------
echo "==> Ensuring Data Pump directory exists..."
docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s ${ORACLE_CONNECT} <<SQL
WHENEVER SQLERROR CONTINUE
CREATE OR REPLACE DIRECTORY ${DPDIR} AS '/dpdump';
GRANT READ, WRITE ON DIRECTORY ${DPDIR} TO SYSTEM;
EXIT
SQL" >/dev/null 2>&1

for FULL_TABLE in "$@"; do
  echo "--------------------------------------------------------------------------------"
  echo "==> Processing: ${FULL_TABLE}"
  echo "--------------------------------------------------------------------------------"

  # Parse schema/table
  SCHEMA="${FULL_TABLE%%.*}"
  TABLE="${FULL_TABLE#*.}"

  if [[ -z "$SCHEMA" || -z "$TABLE" || "$SCHEMA" == "$TABLE" ]]; then
    echo "Warning: Invalid table format '${FULL_TABLE}'. Skipping." >&2
    continue
  fi

  # Filenames and formatting
  LOWER_SCHEMA=$(echo "$SCHEMA" | tr '[:upper:]' '[:lower:]')
  LOWER_TABLE=$(echo "$TABLE" | tr '[:upper:]' '[:lower:]')
  PG_SCHEMA="${PG_SCHEMA:-$LOWER_SCHEMA}"
  PG_TABLE="${LOWER_TABLE}"
  SAFE_NAME="${SCHEMA}_${TABLE}"
  DDL_FILE="${OUT_PREFIX}_${SAFE_NAME}_schema.sql"
  DATA_FILE="${OUT_PREFIX}_${SAFE_NAME}_data.sql"

  # 1) Ensure Oracle user exists and Import table into Oracle XE
  # ----------------------------
  echo "==> [1/3] Importing ${SCHEMA}.${TABLE} to Oracle XE..."
  docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s ${ORACLE_CONNECT} <<SQL
WHENEVER SQLERROR CONTINUE
DECLARE
  v_count NUMBER;
BEGIN
  SELECT count(*) INTO v_count FROM dba_users WHERE username = UPPER('${SCHEMA}');
  IF v_count = 0 THEN
    EXECUTE IMMEDIATE 'CREATE USER ${SCHEMA} IDENTIFIED BY \"${ORACLE_PASSWORD}\" DEFAULT TABLESPACE USERS TEMPORARY TABLESPACE TEMP';
    EXECUTE IMMEDIATE 'GRANT CONNECT, RESOURCE, UNLIMITED TABLESPACE TO ${SCHEMA}';
  END IF;
END;
/
EXIT
SQL" >/dev/null 2>&1

  docker exec -i "$ORACLE_CONTAINER" bash -lc "
    impdp ${ORACLE_CONNECT} \
      DIRECTORY=${DPDIR} \
      DUMPFILE=${DUMPFILE} \
      TABLES=${SCHEMA}.${TABLE} \
      TABLE_EXISTS_ACTION=REPLACE \
      EXCLUDE=CONSTRAINT,REF_CONSTRAINT,TRIGGER \
      LOGFILE=imp_${SAFE_NAME}.log
  "

  # 2) Export to Postgres using Ora2Pg
  # ----------------------------
  echo "==> [2/3] Exporting to PostgreSQL..."
  
  docker exec -i "$ORA2PG_CONTAINER" bash -lc "
    cat > /tmp/ora2pg_${SAFE_NAME}.conf <<CONF
ORACLE_DSN  dbi:Oracle:host=oracle;service_name=${ORACLE_SERVICE};port=1521
ORACLE_USER ${ORA2PG_ORACLE_USER}
ORACLE_PWD  ${ORA2PG_ORACLE_PWD}
PG_VERSION  ${PG_VERSION}
PG_SCHEMA   ${PG_SCHEMA}
SCHEMA      ${SCHEMA}
TABLES      ${TABLE}
OUTPUT      ${OUT_DIR}
PRESERVE_CASE 0
DATA_SKIP_NONEXISTENT 0
PG_NUMERIC_TYPE 1
SKIP_FKEY 1
FKEY_DEFER 1
CONF
    ora2pg -c /tmp/ora2pg_${SAFE_NAME}.conf -t TABLE -o ${OUT_DIR}/${DDL_FILE} >/dev/null
  "

  # Apply DDL
  docker exec -i "$PG_CONTAINER" bash -lc "psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -c 'CREATE SCHEMA IF NOT EXISTS ${PG_SCHEMA};' >/dev/null"
  docker exec -i "$PG_CONTAINER" bash -lc "psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -c 'DROP TABLE IF EXISTS ${PG_SCHEMA}.${PG_TABLE} CASCADE;' >/dev/null"
  
  # Strip FKs from DDL for single table batches
  docker exec -i "$ORA2PG_CONTAINER" bash -lc "grep -v 'FOREIGN KEY' ${OUT_DIR}/${DDL_FILE} > ${OUT_DIR}/${DDL_FILE}.tmp && mv ${OUT_DIR}/${DDL_FILE}.tmp ${OUT_DIR}/${DDL_FILE}"
  docker exec -i "$PG_CONTAINER" bash -lc "psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -c 'SET search_path TO ${PG_SCHEMA};' -f ${OUT_DIR}/${DDL_FILE} >/dev/null"

  # Export and Apply Data
  docker exec -i "$ORA2PG_CONTAINER" bash -lc "ora2pg -c /tmp/ora2pg_${SAFE_NAME}.conf -t INSERT -o ${OUT_DIR}/${DATA_FILE} >/dev/null"
  docker exec -i "$PG_CONTAINER" bash -lc "psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -c 'SET search_path TO ${PG_SCHEMA};' -f ${OUT_DIR}/${DATA_FILE} >/dev/null"

  # 3) Cleanup Oracle
  # ----------------------------
  echo "==> [3/3] Freeing space in Oracle XE..."
  docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s ${ORACLE_CONNECT} <<SQL
WHENEVER SQLERROR CONTINUE
DROP TABLE ${SCHEMA}.${TABLE} CASCADE CONSTRAINTS PURGE;
EXIT
SQL" >/dev/null 2>&1

  echo "==> Done: ${FULL_TABLE} migrated."
done

echo
echo "==> Batch complete."
