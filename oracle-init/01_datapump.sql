-- ==========================================================
-- oracle-xe-batch-migrator
-- Data Pump Directory Initialization Script (PDB: XEPDB1)
-- ==========================================================

WHENEVER SQLERROR EXIT FAILURE
SET SERVEROUTPUT ON
SET ECHO ON

PROMPT ============================================
PROMPT Switching to PDB XEPDB1
PROMPT ============================================

ALTER SESSION SET CONTAINER = XEPDB1;
SHOW CON_NAME;

PROMPT ============================================
PROMPT Creating or Replacing DIRECTORY DPDIR
PROMPT ============================================

BEGIN
  EXECUTE IMMEDIATE 'CREATE OR REPLACE DIRECTORY DPDIR AS ''/dpdump''';
  DBMS_OUTPUT.PUT_LINE('Directory DPDIR created/replaced -> /dpdump');
END;
/

PROMPT ============================================
PROMPT Granting privileges (skip SYSTEM)
PROMPT ============================================

-- Grant only to APP if it exists (or to another user you prefer)
DECLARE
  user_exists NUMBER;
BEGIN
  SELECT COUNT(*) INTO user_exists
  FROM dba_users
  WHERE username = 'APP';

  IF user_exists = 1 THEN
    EXECUTE IMMEDIATE 'GRANT READ, WRITE ON DIRECTORY DPDIR TO APP';
    DBMS_OUTPUT.PUT_LINE('Granted READ/WRITE on DPDIR to APP.');
  ELSE
    DBMS_OUTPUT.PUT_LINE('User APP not found. Skipping grant.');
  END IF;
END;
/

PROMPT ============================================
PROMPT Verifying DIRECTORY
PROMPT ============================================

COLUMN directory_name FORMAT A15
COLUMN directory_path FORMAT A40

SELECT directory_name, directory_path
FROM dba_directories
WHERE directory_name = 'DPDIR';

PROMPT ============================================
PROMPT Data Pump initialization completed.
PROMPT ============================================
