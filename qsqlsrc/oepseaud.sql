-- ============================================================================
-- OEPSEAUD - Post-Ship Order Edit audit log
-- One row per changed value per save (freight, tax, order comments,
-- line comments). Written by the OEPSE web service.
--
-- Unqualified on purpose: build with DFTRDBCOL so the same file creates the
-- table in the project library on Dev3 and in RPCLIB at promotion.
--
--   RUNSQLSTM SRCSTMF('/home/JFONDA/dev/ordereditportal/qsqlsrc/oepseaud.sql')
--             COMMIT(*NONE) NAMING(*SQL) DFTRDBCOL(PRJ260221)
-- ============================================================================

CREATE OR REPLACE TABLE OEPSEAUD (
  AUD_ID      BIGINT        GENERATED ALWAYS AS IDENTITY
                            (START WITH 1 INCREMENT BY 1),
  AUD_TS      TIMESTAMP     NOT NULL DEFAULT CURRENT TIMESTAMP,
  AUD_USER    VARCHAR(128)  NOT NULL,
  AUD_ORDER   CHAR(8)       NOT NULL,
  AUD_SEQ     CHAR(4)       NOT NULL DEFAULT ' ',
  AUD_FIELD   VARCHAR(20)   NOT NULL,
  AUD_BEFORE  VARCHAR(16000) NOT NULL DEFAULT '',
  AUD_AFTER   VARCHAR(16000) NOT NULL DEFAULT '',
  AUD_STATUS  CHAR(1)       NOT NULL DEFAULT 'I',
  CONSTRAINT OEPSEAUD_PK PRIMARY KEY (AUD_ID),
  CONSTRAINT OEPSEAUD_FLD CHECK (AUD_FIELD IN ('FREIGHT', 'TAX', 'ORDCMT', 'LINECMT')),
  CONSTRAINT OEPSEAUD_STS CHECK (AUD_STATUS IN ('C', 'I'))
)
RCDFMT OEPSEAUDR;

LABEL ON TABLE OEPSEAUD IS 'Post-Ship Order Edit - Audit Log';

LABEL ON COLUMN OEPSEAUD (
  AUD_ID     IS 'Audit ID',
  AUD_TS     IS 'Saved At',
  AUD_USER   IS 'Web User',
  AUD_ORDER  IS 'Order Number',
  AUD_SEQ    IS 'Line Seq',
  AUD_FIELD  IS 'Field Changed',
  AUD_BEFORE IS 'Before Value',
  AUD_AFTER  IS 'After Value',
  AUD_STATUS IS 'C=Complete I=Incomplete'
);

LABEL ON COLUMN OEPSEAUD (
  AUD_ID     TEXT IS 'Audit row identity',
  AUD_TS     TEXT IS 'Timestamp of the save',
  AUD_USER   TEXT IS 'Authenticated web user (REMOTE_USER)',
  AUD_ORDER  TEXT IS '8-character order number',
  AUD_SEQ    TEXT IS 'Line sequence; blank for header/order comments',
  AUD_FIELD  TEXT IS 'FREIGHT, TAX, ORDCMT or LINECMT',
  AUD_BEFORE TEXT IS 'Old value; comments as one JSON array',
  AUD_AFTER  TEXT IS 'New value; comments as one JSON array',
  AUD_STATUS TEXT IS 'C after the order update finished, else I'
);

-- Rerunnable: CREATE OR REPLACE TABLE keeps the index, so drop it first
-- (ignore "not found" on the first build).
BEGIN
  DECLARE CONTINUE HANDLER FOR SQLSTATE '42704' BEGIN END;
  DROP INDEX OEPSEAUDX1;
END;

CREATE INDEX OEPSEAUDX1 ON OEPSEAUD (AUD_ORDER, AUD_TS DESC);
