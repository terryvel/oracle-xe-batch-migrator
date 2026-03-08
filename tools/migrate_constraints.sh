#!/usr/bin/env bash
set -euo pipefail

set -a
[ -f .env ] && source .env
set +a

# ----------------------------
# Usage
# ----------------------------
if [[ $# -ne 1 ]]; then
  echo "Usage: $0 SCHEMA (e.g. HR)" >&2
  exit 1
fi

SCHEMA="$1"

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

OUT_DIR="${OUT_DIR:-/out}"   # inside ora2pg container
OUT_PREFIX="${OUT_PREFIX:-constraints}"

# Postgres Version (to avoid ora2pg warning)
PG_VERSION="${PG_VERSION:-16}"
LOWER_SCHEMA=$(echo "$SCHEMA" | tr '[:upper:]' '[:lower:]')
PG_SCHEMA="${PG_SCHEMA:-$LOWER_SCHEMA}"

# Safe filenames
SAFE_NAME="${SCHEMA}_all"

echo "==> Migrating constraints, indexes and triggers for schema: ${SCHEMA}"
echo

# 0) Proactive Cleanup
docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s ${ORACLE_CONNECT} <<SQL
WHENEVER SQLERROR CONTINUE
DROP USER ${SCHEMA} CASCADE;
EXIT
SQL" >/dev/null 2>&1

# 1) Prepare Oracle XE (Metadata Only)
# ----------------------------
echo "==> [1/4] Preparing metadata in Oracle XE..."

# Ensure DPDIR exists and create user if it doesn't exist
docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s ${ORACLE_CONNECT} <<SQL
WHENEVER SQLERROR CONTINUE
CREATE OR REPLACE DIRECTORY ${DPDIR} AS '/dpdump';
GRANT READ, WRITE ON DIRECTORY ${DPDIR} TO SYSTEM;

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

# Import METADATA_ONLY so Ora2Pg can see the structures
echo "    - Importing metadata from ${DUMPFILE}..."
docker exec -i "$ORACLE_CONTAINER" bash -lc "
  impdp ${ORACLE_CONNECT} \
    DIRECTORY=${DPDIR} \
    DUMPFILE=${DUMPFILE} \
    SCHEMAS=${SCHEMA} \
    CONTENT=METADATA_ONLY \
    TABLE_EXISTS_ACTION=REPLACE \
    LOGFILE=imp_metadata_${SCHEMA}.log || [ \$? -eq 5 ]
" >/dev/null 2>&1

# ----------------------------
# 2) Generate Ora2Pg Config
# ----------------------------
echo "==> [2/4] Generating Ora2Pg config..."
docker exec -i "$ORA2PG_CONTAINER" bash -lc "
cat > /tmp/ora2pg_${SAFE_NAME}.conf <<CONF
ORACLE_DSN  dbi:Oracle:host=oracle;service_name=${ORACLE_SERVICE};port=1521
ORACLE_USER ${ORA2PG_ORACLE_USER}
ORACLE_PWD  ${ORA2PG_ORACLE_PWD}
PG_VERSION  ${PG_VERSION}
PG_SCHEMA   ${PG_SCHEMA}
SCHEMA      ${SCHEMA}
OUTPUT      ${OUT_DIR}
PRESERVE_CASE 0
PG_NUMERIC_TYPE 1
CONF
"

# ----------------------------
# 3) Extract and Apply Indexes/Constraints
# ----------------------------
echo "==> [3/4] Extracting and applying indexes and constraints..."
FILE_RAW="${OUT_PREFIX}_${SAFE_NAME}_raw.sql"
FILE_FILTERED="${OUT_PREFIX}_${SAFE_NAME}_indices_constraints.sql"

docker exec -i "$ORA2PG_CONTAINER" bash -lc "
cat >> /tmp/ora2pg_${SAFE_NAME}.conf <<CONF
EXPORT_SCHEMA 0
EXPORT_TABLE 0
EXPORT_INDEX 1
EXPORT_CONSTRAINTS 1
PG_DSN  
CONF
ora2pg -c /tmp/ora2pg_${SAFE_NAME}.conf -t TABLE -o ${OUT_DIR}/${FILE_RAW}
"

# Refined regex to capture Foreign Keys and unique indexes
echo "    - Harvesting indices and constraints..."
docker exec -i "$ORA2PG_CONTAINER" bash -lc "
grep -Ei \"ALTER TABLE .* ADD (PRIMARY KEY|UNIQUE|CONSTRAINT|FOREIGN KEY)|CREATE (UNIQUE )?INDEX\" ${OUT_DIR}/${FILE_RAW} > ${OUT_DIR}/${FILE_FILTERED} || true
"

if docker exec -i "$PG_CONTAINER" [ -f "${OUT_DIR}/${FILE_FILTERED}" ]; then
  docker exec -i "$PG_CONTAINER" bash -lc "psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -c 'SET search_path TO ${PG_SCHEMA};' -f ${OUT_DIR}/${FILE_FILTERED}"
  echo "    - Applied to Postgres."
else
  echo "    - (No indices/constraints found)"
fi

# Extract and Apply Triggers
echo "    - Extracting triggers..."
FILE_TRIGGERS="${OUT_PREFIX}_${SAFE_NAME}_triggers.sql"
docker exec -i "$ORA2PG_CONTAINER" bash -lc "
ora2pg -c /tmp/ora2pg_${SAFE_NAME}.conf -t TRIGGER -o ${OUT_DIR}/${FILE_TRIGGERS}
"

if docker exec -i "$PG_CONTAINER" [ -f "${OUT_DIR}/${FILE_TRIGGERS}" ]; then
  docker exec -i "$PG_CONTAINER" bash -lc "psql -U ${POSTGRES_USER} -d ${POSTGRES_DB} -c 'SET search_path TO ${PG_SCHEMA};' -f ${OUT_DIR}/${FILE_TRIGGERS}"
  echo "    - Triggers applied."
fi

# ----------------------------
# 4) Cleanup Oracle XE
# ----------------------------
echo "==> [4/4] Cleaning up Oracle XE..."
docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s ${ORACLE_CONNECT} <<SQL
WHENEVER SQLERROR CONTINUE
DROP USER ${SCHEMA} CASCADE;
EXIT
SQL" >/dev/null 2>&1

echo "==> Done: Constraints, indexes and triggers migrated for ${SCHEMA}."
