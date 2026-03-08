#!/usr/bin/env bash
set -euo pipefail

# ----------------------------
# Environment
# ----------------------------
set -a
[ -f .env ] && source .env
set +a

CONTAINER="${ORACLE_CONTAINER:-oracle-xe}"
ORACLE_PASSWORD="${ORACLE_PASSWORD:-OraclePwd123!}"
ORACLE_SERVICE="${ORACLE_SERVICE:-XEPDB1}"
CONNECT="system/\"${ORACLE_PASSWORD}\"@${ORACLE_SERVICE}"
DPDIR="${DPDIR:-DPDIR}"
DUMPFILE="${DUMPFILE:-backup.dmp}"

# 1. Create a temporary Master Table for inspection
JOB_NAME="LST_$(date +%s)"

echo "==> Listing tables from ${DUMPFILE}..."

# Ensure DPDIR exists and run impdp MASTER_ONLY
docker exec -i "$CONTAINER" bash -lc "
  sqlplus -s ${CONNECT} <<SQL
    WHENEVER SQLERROR CONTINUE
    CREATE OR REPLACE DIRECTORY ${DPDIR} AS '/dpdump';
    EXIT
SQL
  impdp ${CONNECT} DIRECTORY=${DPDIR} DUMPFILE=${DUMPFILE} MASTER_ONLY=YES JOB_NAME=${JOB_NAME} >/dev/null 2>&1
"

echo "--------------------------------------------------------------------------------"
printf "%-40s | %-12s | %-10s\n" "SCHEMA.TABLE" "ROWS" "EST. SIZE"
echo "--------------------------------------------------------------------------------"

# Query master table for details
docker exec -i "$CONTAINER" bash -lc "
  sqlplus -s ${CONNECT} <<SQL
    SET LINESIZE 200
    SET PAGESIZE 0
    SET FEEDBACK OFF
    COLUMN OUT_LINE FORMAT A100
    SELECT OBJECT_SCHEMA || '.' || OBJECT_NAME || 
           '|' || NVL(TO_CHAR(COMPLETED_ROWS), '0') || 
           '|' || ROUND(SIZE_ESTIMATE/1024/1024, 2) || ' MB' as OUT_LINE
    FROM SYSTEM.${JOB_NAME}
    WHERE OBJECT_TYPE = 'TABLE_DATA'
    ORDER BY OBJECT_SCHEMA, OBJECT_NAME;
    DROP TABLE SYSTEM.${JOB_NAME};
    EXIT;
SQL
" | while read -r line; do
  if [[ -n "$line" && "$line" == *"|"* ]]; then
    IFS='|' read -r ST ROWS SIZE <<< "$line"
    printf "%-40s | %-12s | %-10s\n" "$ST" "$ROWS" "$SIZE"
  fi
done
echo "--------------------------------------------------------------------------------"
echo "Note: Tables and rows are retrieved directly from ${DUMPFILE} metadata."