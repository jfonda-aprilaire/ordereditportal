**free
// =====================================================================
//  OEPSEINQ  -  Post-Ship Order Edit: load one order for editing
//  Project : Post-Ship Order Edit (260221)
//  Source  : ordereditportal/qrpglesrc/OEPSEINQ.sqlrpgle
//  Reads   : RPCLIB.ORHEADLA  (header)        RPCLIB.ORLINELA (lines, tax)
//            RPCLIB.OELOC01A  (order comments) RPCLIB.OELLC01A (line cmts)
//            RPCLIB."O.CARIER" (freight gate)   RPCLIB.WEBSVCACC (authority)
//            PRJ260221.OEPSEVER (version token UDF)
//  Deploys : orderEditInquiry  on RestSrv01 (Dev3)
//
//  One order number in -> status + authority + order + freight + tax
//  + order comments + lines + line comments out. Read only.
//
//  Only status S orders load: S = shipped, not yet invoiced (ORD033 sets
//  I). Anything else is 409 so the page never shows an uneditable order
//  as if it could be saved.
//
//  DEV QUALIFIERS: OEPSEVER is PRJ260221.OEPSEVER while on Dev3. Change
//  to the promoted library at promotion -- one place, wVersion fetch.
//
//  Compile:
//    CRTSQLRPGI OBJ(PRJ260221/OEPSEINQ)
//               SRCSTMF('/home/JFONDA/dev/ordereditportal/qrpglesrc/OEPSEINQ.sqlrpgle')
//               CVTCCSID(*JOB) OBJTYPE(*PGM) COMMIT(*NONE) DBGVIEW(*SOURCE)
// =====================================================================

ctl-opt dftactgrp(*no) actgrp(*new)
        option(*srcstmt: *nodebugio: *noshowcpy)
        decedit('0.') datfmt(*iso)
        pgminfo(*pcml: *module: *dclcase);

// ---------------------------------------------------------------------
//  Constants
//
//  Limits are screen limits. If an order has more than these, the load
//  is refused (413) rather than truncated: Save rewrites comments from
//  what the page holds, so a truncated load would delete the rest.
//  OER012 caps line comments at 100 per line.
// ---------------------------------------------------------------------
dcl-c MAX_ORDCMT   100;
dcl-c MAX_LINES    200;
dcl-c MAX_LINECMT  1000;
dcl-c SERVICE_NM   'Order Edit';
dcl-c SERVICE_UPD  'Order Edit Update';

// ---------------------------------------------------------------------
//  Order header. Subfield ORDER MUST MATCH the SELECT column order --
//  SELECT INTO a DS maps by position, not by name.
//  Names are the JSON keys the browser sees.
// ---------------------------------------------------------------------
dcl-ds order_t qualified template;
  orderNbr          char(8);
  status            char(1);
  class             char(2);        // '10' = e-store: comments only
  terms             char(2);
  prepaidCode       char(1);        // blank = Prepay & Add; Y/X = prepaid
  customerNbr       char(6);
  customerName      char(28);
  customerPO        char(20);
  shipToName        char(28);
  shipToAddr1       char(28);
  shipToAddr2       char(28);
  shipToAddr3       char(28);
  shipToCity        char(20);
  shipToState       char(2);
  shipToZip         char(9);
  carrierNbr        char(3);
  carrierName       char(25);
  shipDate          char(10);       // ISO, blank when HSHPDT = 0
  freightAllowance  packed(7:2);    // HFALLO: ORD033 drops freight below it
  version           char(64);       // send back unchanged on save
end-ds;

dcl-ds freight_t qualified template;
  amount            packed(7:2);
  editable          char(1);        // Y/N
  reason            char(40);       // why not editable
end-ds;

dcl-ds tax_t qualified template;
  found             char(1);        // Y/N
  seq               char(4);
  code              char(4);        // LSALCD
  amount            packed(9:2);
  editable          char(1);
  reason            char(40);
end-ds;

dcl-ds orderCmt_t qualified template;
  text              char(60);
  type              char(1);        // F/blank footer, H header, B billing, other kept
end-ds;

dcl-ds line_t qualified template;
  seq               char(4);
  item              char(8);
  description       char(25);
  status            char(1);
  qtyOrdered        packed(9:0);
  qtyShipped        packed(9:0);
  qtyBackordered    packed(9:0);
end-ds;

dcl-ds lineCmt_t qualified template;
  seq               char(4);        // matches line_t.seq
  text              char(25);
  type              char(1);
end-ds;

dcl-ds status_t qualified template;
  code           int(10);
  dcl-ds message;
    ID           char(7);
    text         char(100);
  end-ds;
end-ds;

// ---------------------------------------------------------------------
//  Procedure interface
//
//  requestUser is *TRANSPORT_METADATA / REMOTE_USER in IWS.
//  orderNbr is *QUERY_PARAM.
//
//  ORDERING IS LOAD-BEARING: each *_LENGTH must sit IMMEDIATELY BEFORE
//  its array, or IWS serialises every slot.
// ---------------------------------------------------------------------
dcl-pi OEPSEINQ;
  // --- input ---
  requestUser           char(10)  const;
  orderNbr              char(10)  const;   // 8 digits

  // --- output ---
  status                likeds(status_t);
  authority             char(4);           // VIEW / EDIT
  order                 likeds(order_t);
  freight               likeds(freight_t);
  tax                   likeds(tax_t);
  orderComments_LENGTH  int(10);
  orderComments         likeds(orderCmt_t) dim(MAX_ORDCMT);
  lines_LENGTH          int(10);
  lines                 likeds(line_t)     dim(MAX_LINES);
  lineComments_LENGTH   int(10);
  lineComments          likeds(lineCmt_t)  dim(MAX_LINECMT);
end-pi;

// ---------------------------------------------------------------------
//  Work fields
// ---------------------------------------------------------------------
dcl-s wInput     varchar(10);
dcl-s wOrder     char(8);
dcl-s wCount     int(10);
dcl-s wPpamt     packed(7:2);
dcl-s wTaxCount  int(10);
dcl-s wUps       char(1);
dcl-s wFrc       char(1);

exec sql SET OPTION
    commit    = *none,
    closqlcsr = *endmod,
    naming    = *sql,
    datfmt    = *iso;

// =====================================================================
//  Main
// =====================================================================
clear status;
clear authority;
clear order;
clear freight;
clear tax;
clear orderComments;
clear lines;
clear lineComments;
orderComments_LENGTH = 0;
lines_LENGTH         = 0;
lineComments_LENGTH  = 0;

// ---------------------------------------------------------------------
//  Authority. 'Order Edit' row = may view; 'Order Edit Update' row =
//  may save. Either one lets the order load.
// ---------------------------------------------------------------------
wCount = 0;
exec sql
  SELECT COUNT(*) INTO :wCount
    FROM RPCLIB.WEBSVCACC
   WHERE USERID     = UPPER(:requestUser)
     AND WEBSERVICE = :SERVICE_UPD;

if SQLCODE >= 0 and wCount > 0;
  authority = 'EDIT';
else;
  wCount = 0;
  exec sql
    SELECT COUNT(*) INTO :wCount
      FROM RPCLIB.WEBSVCACC
     WHERE USERID     = UPPER(:requestUser)
       AND WEBSERVICE = :SERVICE_NM;
  if SQLCODE < 0 or wCount = 0;
    status.code         = 401;
    status.message.ID   = 'OEP0401';
    status.message.text = 'Not authorised for ' + %trim(SERVICE_NM) + '.';
    return;
  endif;
  authority = 'VIEW';
endif;

// ---------------------------------------------------------------------
//  Validate the order number: exactly 8 digits. The 5-char HORDR5
//  repeats across prefixes, so it is never accepted or used.
// ---------------------------------------------------------------------
wInput = %trim(orderNbr);

if %len(wInput) <> 8 or %check('0123456789' : wInput) > 0;
  status.code         = 400;
  status.message.ID   = 'OEP0400';
  status.message.text = 'Order number must be 8 digits.';
  return;
endif;

wOrder = wInput;

// ---------------------------------------------------------------------
//  Header. HSHPDT is YYMMDD with century in HSHPCN (ORD033 reverses it
//  to MMDDYY only for printing).
// ---------------------------------------------------------------------
exec sql
  SELECT HORDR#, HSTATS, HCLASS, HTERMS, HPRPCD,
         HCUST#, HCNAME, HCPOR#,
         HSNAME, HSADR1, HSADR2, HSADR3, HSCITY, HSSTTE, HSZIPC,
         HSHVIA, HCARRN,
         CASE WHEN HSHPDT = 0 THEN ''
              ELSE SUBSTR(DIGITS(HSHPCN) CONCAT DIGITS(HSHPDT), 1, 4) CONCAT '-'
                   CONCAT SUBSTR(DIGITS(HSHPCN) CONCAT DIGITS(HSHPDT), 5, 2) CONCAT '-'
                   CONCAT SUBSTR(DIGITS(HSHPCN) CONCAT DIGITS(HSHPDT), 7, 2)
         END,
         HFALLO, '',
         HPPAMT
    INTO :order, :wPpamt
    FROM RPCLIB.ORHEADLA
   WHERE HORDR# = :wOrder
   FETCH FIRST 1 ROW ONLY;

if SQLCODE = 100;
  status.code         = 404;
  status.message.ID   = 'OEP0404';
  status.message.text = 'Order ' + wOrder + ' not found.';
  return;
endif;

if SQLCODE < 0;
  status.code         = 500;
  status.message.ID   = 'OEP0500';
  status.message.text = 'Error reading order header (SQLSTATE '
                      + SQLSTATE + ').';
  return;
endif;

if order.status <> 'S';
  status.code         = 409;
  status.message.ID   = 'OEP0409';
  status.message.text = 'Order ' + wOrder + ' is in status ' + order.status
                      + '. Only shipped (S) orders can be edited.';
  clear order;
  return;
endif;

// ---------------------------------------------------------------------
//  Size check before loading anything (see MAX_* above).
// ---------------------------------------------------------------------
if overLimit();
  return;
endif;

// ---------------------------------------------------------------------
//  Version token -- same function OEPSEUPD checks under the lock.
// ---------------------------------------------------------------------
exec sql VALUES PRJ260221.OEPSEVER(:wOrder) INTO :order.version;

if SQLCODE < 0;
  status.code         = 500;
  status.message.ID   = 'OEP0501';
  status.message.text = 'Error building order version (SQLSTATE '
                      + SQLSTATE + ').';
  return;
endif;

// ---------------------------------------------------------------------
//  Freight gate -- same rule as OER043W (~line 1485) plus its
//  HCLASS '10' skip on update.
// ---------------------------------------------------------------------
freight.amount   = wPpamt;
freight.editable = 'N';

select;
  when order.class = '10';
    freight.reason = 'E-store order';
  when order.terms = 'S ';
    freight.reason = 'Terms S';
  when order.prepaidCode = 'Y' or order.prepaidCode = 'X';
    freight.reason = 'Prepaid code ' + order.prepaidCode;
  other;
    // OCARIER in OER043W is an override to RPCLIB/O.CARIER (OEC043W).
    exec sql
      SELECT CFLUPS, CFLFRC INTO :wUps, :wFrc
        FROM RPCLIB."O.CARIER"
       WHERE SHVIA = :order.carrierNbr
       FETCH FIRST 1 ROW ONLY;
    select;
      when SQLCODE = 100;
        freight.reason = 'Carrier ' + order.carrierNbr + ' not found';
      when SQLCODE < 0;
        freight.reason = 'Error reading carrier';
      when wUps <> 'Y' or wFrc = 'Y';
        freight.reason = 'Carrier does not add freight';
      other;
        freight.editable = 'Y';
    endsl;
endsl;

// ---------------------------------------------------------------------
//  Tax line. Exactly one is editable; none or several = read only.
// ---------------------------------------------------------------------
wTaxCount = 0;
exec sql
  SELECT COUNT(*) INTO :wTaxCount
    FROM RPCLIB.ORLINELA
   WHERE LORDR# = :wOrder
     AND LDELCD <> 'D'
     AND LGRPCD = '40'
     AND (LSALCD = '2220' OR LSALCD BETWEEN '2301' AND '2356');

tax.found    = 'N';
tax.editable = 'N';

if wTaxCount >= 1;
  exec sql
    SELECT LSEQN#, LSALCD, LEXTAM
      INTO :tax.seq, :tax.code, :tax.amount
      FROM RPCLIB.ORLINELA
     WHERE LORDR# = :wOrder
       AND LDELCD <> 'D'
       AND LGRPCD = '40'
       AND (LSALCD = '2220' OR LSALCD BETWEEN '2301' AND '2356')
     ORDER BY LSEQN#
     FETCH FIRST 1 ROW ONLY;
  tax.found = 'Y';
  select;
    when order.class = '10';
      tax.reason = 'E-store order';
    when wTaxCount > 1;
      tax.reason = 'More than one tax line';
    other;
      tax.editable = 'Y';
  endsl;
else;
  tax.reason = 'No tax line on this order';
endif;

// ---------------------------------------------------------------------
//  Order comments, in OCLIN# order (the order ORD033 prints them).
// ---------------------------------------------------------------------
exec sql
  DECLARE ocCsr CURSOR FOR
  SELECT OCCOM, OCTYP
    FROM RPCLIB.OELOC01A
   WHERE OCORD = :wOrder
   ORDER BY OCLIN#;

exec sql OPEN ocCsr;
if SQLCODE < 0;
  failRead('order comments');
  return;
endif;
exec sql FETCH NEXT FROM ocCsr FOR :MAX_ORDCMT ROWS INTO :orderComments;
if SQLCODE < 0;
  failRead('order comments');
  exec sql CLOSE ocCsr;
  return;
endif;
orderComments_LENGTH = SQLER3;
exec sql CLOSE ocCsr;

// ---------------------------------------------------------------------
//  Lines: not deleted, tax line excluded (it has its own box).
// ---------------------------------------------------------------------
exec sql
  DECLARE lnCsr CURSOR FOR
  SELECT LSEQN#, LITEM#, LDESCR, LSTATS, LQTYOR, LQTYSH, LQTYBO
    FROM RPCLIB.ORLINELA
   WHERE LORDR# = :wOrder
     AND LDELCD <> 'D'
     AND NOT (LGRPCD = '40'
              AND (LSALCD = '2220' OR LSALCD BETWEEN '2301' AND '2356'))
   ORDER BY LSEQN#;

exec sql OPEN lnCsr;
if SQLCODE < 0;
  failRead('order lines');
  return;
endif;
exec sql FETCH NEXT FROM lnCsr FOR :MAX_LINES ROWS INTO :lines;
if SQLCODE < 0;
  failRead('order lines');
  exec sql CLOSE lnCsr;
  return;
endif;
lines_LENGTH = SQLER3;
exec sql CLOSE lnCsr;

// ---------------------------------------------------------------------
//  Line comments, flat; the page groups them by seq.
// ---------------------------------------------------------------------
exec sql
  DECLARE lcCsr CURSOR FOR
  SELECT LCSEQ, LCCOM, LCTYP
    FROM RPCLIB.OELLC01A
   WHERE LCORD = :wOrder
   ORDER BY LCSEQ, LCLIN#;

exec sql OPEN lcCsr;
if SQLCODE < 0;
  failRead('line comments');
  return;
endif;
exec sql FETCH NEXT FROM lcCsr FOR :MAX_LINECMT ROWS INTO :lineComments;
if SQLCODE < 0;
  failRead('line comments');
  exec sql CLOSE lcCsr;
  return;
endif;
lineComments_LENGTH = SQLER3;
exec sql CLOSE lcCsr;

status.code         = 200;
status.message.ID   = 'OEP0000';
status.message.text = 'OK';

return;

// =====================================================================
//  overLimit - refuse orders bigger than the screen can hold
// =====================================================================
dcl-proc overLimit;
  dcl-pi *n ind end-pi;

  dcl-s nOc int(10);
  dcl-s nLn int(10);
  dcl-s nLc int(10);

  exec sql
    SELECT (SELECT COUNT(*) FROM RPCLIB.OELOC01A WHERE OCORD = :wOrder),
           (SELECT COUNT(*) FROM RPCLIB.ORLINELA
             WHERE LORDR# = :wOrder AND LDELCD <> 'D'),
           (SELECT COUNT(*) FROM RPCLIB.OELLC01A WHERE LCORD = :wOrder)
      INTO :nOc, :nLn, :nLc
      FROM SYSIBM.SYSDUMMY1;

  if SQLCODE < 0;
    failRead('order size');
    return *on;
  endif;

  if nOc > MAX_ORDCMT or nLn > MAX_LINES or nLc > MAX_LINECMT;
    status.code         = 413;
    status.message.ID   = 'OEP0413';
    status.message.text = 'Order is too large for this screen ('
                        + %char(nLn) + ' lines, '
                        + %char(nOc + nLc) + ' comments). Use the green screen.';
    return *on;
  endif;

  return *off;
end-proc;

// =====================================================================
//  failRead - 500 for a failed read of <what>
// =====================================================================
dcl-proc failRead;
  dcl-pi *n;
    what varchar(30) const;
  end-pi;

  status.code         = 500;
  status.message.ID   = 'OEP0500';
  status.message.text = 'Error reading ' + what
                      + ' (SQLSTATE ' + SQLSTATE + ').';
end-proc;
