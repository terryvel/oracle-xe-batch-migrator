#!/usr/bin/env bash
set -euo pipefail

# ----------------------------
# Environment
# ----------------------------
set -a
[ -f .env ] && source .env
set +a

ORACLE_CONTAINER="${ORACLE_CONTAINER:-oracle-xe}"
ORACLE_SERVICE="${ORACLE_SERVICE:-XEPDB1}"
ORACLE_PASSWORD="${ORACLE_PASSWORD:-OraclePwd123!}"
ORACLE_CONNECT="system/${ORACLE_PASSWORD}@${ORACLE_SERVICE}"
DPDIR="${DPDIR:-DPDIR}"
DUMPFILE="${DUMPFILE:-backup.dmp}"

# ----------------------------
# Usage
# ----------------------------
usage() {
  echo "Usage: $0 {load|drop|recreate} SCHEMA" >&2
  echo "       $0 list-schemas" >&2
  echo "Example: $0 load HR" >&2
  echo "Example: $0 drop HR" >&2
  echo "Example: $0 recreate HR" >&2
  echo "Example: $0 list-schemas" >&2
  exit 1
}

if [[ $# -eq 1 && "$1" == "list-schemas" ]]; then
  ACTION="$1"
  SCHEMA=""
elif [[ $# -eq 2 ]]; then
  ACTION="$1"
  SCHEMA="$(echo "$2" | tr '[:lower:]' '[:upper:]')"
else
  usage
fi

# ----------------------------
# Functions
# ----------------------------

drop_schema() {
  echo "==> Dropping Oracle schema: ${SCHEMA}..."
  docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s ${ORACLE_CONNECT} <<SQL
WHENEVER SQLERROR CONTINUE
DROP USER ${SCHEMA} CASCADE;
EXIT
SQL"
  echo "==> Done."
}

load_schema() {
  echo "==> Loading Oracle schema: ${SCHEMA} from ${DUMPFILE}..."
  
  # Ensure user exists (minimal recreate)
  docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s ${ORACLE_CONNECT} <<SQL
WHENEVER SQLERROR CONTINUE
DECLARE
  v_count NUMBER;
BEGIN
  SELECT count(*) INTO v_count FROM dba_users WHERE username = '${SCHEMA}';
  IF v_count = 0 THEN
    EXECUTE IMMEDIATE 'CREATE USER ${SCHEMA} IDENTIFIED BY \"${ORACLE_PASSWORD}\" DEFAULT TABLESPACE USERS TEMPORARY TABLESPACE TEMP';
    EXECUTE IMMEDIATE 'GRANT CONNECT, RESOURCE, UNLIMITED TABLESPACE TO ${SCHEMA}';
    DBMS_OUTPUT.PUT_LINE('User ${SCHEMA} created.');
  END IF;
END;
/
EXIT
SQL"

  # Run impdp
  docker exec -i "$ORACLE_CONTAINER" impdp "${ORACLE_CONNECT}" \
    DIRECTORY="${DPDIR}" \
    DUMPFILE="${DUMPFILE}" \
    SCHEMAS="${SCHEMA}" \
    TABLE_EXISTS_ACTION=REPLACE \
    EXCLUDE=USER \
    TRANSFORM=DISABLE_ARCHIVE_LOGGING:Y \
    LOGFILE="imp_${SCHEMA}_$(date +%Y%m%d_%H%M%S).log"

  echo "==> Load complete for ${SCHEMA}."
}

list_schemas() {
  echo "==> Extracting schema names from ${DUMPFILE}..."
  
  local TMP_SQL="schemas_list.sql"
  local TMP_LOG="schemas_extract.log"

  # Ensure DPDIR exists in Oracle
  docker exec -i "$ORACLE_CONTAINER" bash -lc "sqlplus -s ${ORACLE_CONNECT} <<SQL
WHENEVER SQLERROR CONTINUE
CREATE OR REPLACE DIRECTORY ${DPDIR} AS '/dpdump';
GRANT READ, WRITE ON DIRECTORY ${DPDIR} TO SYSTEM;
EXIT
SQL" >/dev/null 2>&1

  # Cleanup previous attempts if they exist
  docker exec -i "$ORACLE_CONTAINER" rm -f "/dpdump/${TMP_SQL}" "/dpdump/${TMP_LOG}" 2>/dev/null || true

  # Run impdp to generate SQL file with metadata
  # We use INCLUDE=TABLE to trigger CREATE TABLE statements which contain schema names
  docker exec -i "$ORACLE_CONTAINER" bash -lc "
    impdp ${ORACLE_CONNECT} \
      DIRECTORY=${DPDIR} \
      DUMPFILE=${DUMPFILE} \
      CONTENT=METADATA_ONLY \
      SQLFILE=${TMP_SQL} \
      LOGFILE=${TMP_LOG} \
      INCLUDE=TABLE \
      EXCLUDE=STATISTICS
  "

  echo "==> Schemas found in dump:"
  docker exec -i "$ORACLE_CONTAINER" bash -lc "
    grep -i 'CREATE TABLE' /dpdump/${TMP_SQL} 2>/dev/null \
    | sed -E 's/.*CREATE TABLE \"([^\"]+)\".*/\1/' \
    | sort -u
  "

  # Final cleanup
  docker exec -i "$ORACLE_CONTAINER" rm -f "/dpdump/${TMP_SQL}" "/dpdump/${TMP_LOG}"
}

# ----------------------------
# Main
# ----------------------------

case "$ACTION" in
  drop)
    drop_schema
    ;;
  load)
    load_schema
    ;;
  recreate)
    drop_schema
    load_schema
    ;;
  list-schemas)
    list_schemas
    ;;
  *)
    usage
    ;;
esac
