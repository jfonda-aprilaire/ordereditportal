-- ============================================================================
-- OEPSEVER - Post-Ship Order Edit: version token for one order
--
-- Returns a 64-char hex SHA-256 over everything the edit screen can change
-- plus the header's last-maintained stamp:
--   header  : HLMDCN/HLMDTE/HLMTIM, HSTATS, HPPAMT
--   tax line: LSEQN#, LEXTAM   (LGRPCD '40', LSALCD 2220 or 2301-2356)
--   comments: every OELOC01A and OELLC01A row (number, type, text)
--
-- OEPSEINQ hands it to the page on load; OEPSEUPD recomputes it under the
-- order lock and rejects the save if it differs. One function, so both
-- programs hash exactly the same way.
--
-- Comments are in the hash because OER012 changes them without touching
-- the header's HLM* fields.
--
-- Hashes row by row (H = sha256(H || row)) so there is no LISTAGG size
-- limit however many comments an order has.
--
-- Data files are qualified to RPCLIB on purpose (NAMING *SQL would otherwise
-- resolve them to the project library).
--
--   RUNSQLSTM SRCSTMF('/home/JFONDA/dev/ordereditportal/qsqlsrc/oepsever.sql')
--             COMMIT(*NONE) NAMING(*SQL) DFTRDBCOL(PRJ260221)
-- ============================================================================

CREATE OR REPLACE FUNCTION OEPSEVER (P_ORDER CHAR(8))
  RETURNS CHAR(64)
  LANGUAGE SQL
  SPECIFIC OEPSEVER
  NOT DETERMINISTIC
  READS SQL DATA
  CALLED ON NULL INPUT
  SET OPTION COMMIT = *NONE, DBGVIEW = *SOURCE
BEGIN
  DECLARE V_HASH CHAR(64) DEFAULT '';
  DECLARE V_ROW  VARCHAR(200) DEFAULT '';

  -- Header stamp and freight (no row -> V_ROW stays '', caller handles 404)
  SELECT DIGITS(HLMDCN) CONCAT DIGITS(HLMDTE) CONCAT DIGITS(HLMTIM)
         CONCAT HSTATS CONCAT VARCHAR(HPPAMT)
    INTO V_ROW
    FROM RPCLIB.ORHEADLA
   WHERE HORDR# = P_ORDER
   FETCH FIRST 1 ROW ONLY;

  SET V_HASH = HEX(HASH_SHA256(V_HASH CONCAT 'H' CONCAT V_ROW));

  -- Tax line(s)
  FOR TX AS
    SELECT LSEQN# AS T_SEQ, VARCHAR(LEXTAM) AS T_AMT
      FROM RPCLIB.ORLINELA
     WHERE LORDR# = P_ORDER
       AND LGRPCD = '40'
       AND (LSALCD = '2220' OR LSALCD BETWEEN '2301' AND '2356')
     ORDER BY LSEQN#
  DO
    SET V_HASH = HEX(HASH_SHA256(V_HASH CONCAT 'T' CONCAT T_SEQ CONCAT T_AMT));
  END FOR;

  -- Order comments
  FOR OC AS
    SELECT DIGITS(OCLIN#) AS O_LIN, OCTYP AS O_TYP, OCCOM AS O_COM
      FROM RPCLIB.OELOC01A
     WHERE OCORD = P_ORDER
     ORDER BY OCLIN#, OCTYP, OCCOM
  DO
    SET V_HASH = HEX(HASH_SHA256(V_HASH CONCAT 'O' CONCAT O_LIN
                                 CONCAT O_TYP CONCAT O_COM));
  END FOR;

  -- Line comments
  FOR LC AS
    SELECT LCSEQ AS L_SEQ, DIGITS(LCLIN#) AS L_LIN, LCTYP AS L_TYP, LCCOM AS L_COM
      FROM RPCLIB.OELLC01A
     WHERE LCORD = P_ORDER
     ORDER BY LCSEQ, LCLIN#, LCTYP, LCCOM
  DO
    SET V_HASH = HEX(HASH_SHA256(V_HASH CONCAT 'L' CONCAT L_SEQ CONCAT L_LIN
                                 CONCAT L_TYP CONCAT L_COM));
  END FOR;

  RETURN V_HASH;
END;

LABEL ON SPECIFIC FUNCTION OEPSEVER IS 'Post-Ship Order Edit - version token';
