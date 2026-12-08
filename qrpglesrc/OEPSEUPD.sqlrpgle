**free
// =====================================================================
//  OEPSEUPD  -  Post-Ship Order Edit: save freight, tax and comments
//  Project : Post-Ship Order Edit (260221)
//  Source  : ordereditportal/qrpglesrc/OEPSEUPD.sqlrpgle
//  Reads   : RPCLIB.ORHEADLA  RPCLIB.ORLINELA  RPCLIB.OELOC01A
//            RPCLIB.OELLC01A  RPCLIB."O.CARIER"  RPCLIB.WEBSVCACC
//            PRJ260221.OEPSEVER (version token UDF)
//  Writes  : RPCLIB.ORHEADLA (HPPAMT, HLM*)   RPCLIB.ORLINELA (tax LEXTAM)
//            RPCLIB.OEPOC01  (order comments, PF of OELOC01A)
//            RPCLIB.OEPLC01  (line comments,  PF of OELLC01A)
//            PRJ260221.OEPSEAUD (audit)
//  Calls   : RPCOBJ/OERLKSO  (SO-number lock, OEPLK01)
//  Deploys : orderEditUpdate  on RestSrv01 (Dev3), POST,
//            body = one 'request' structure, input wrapping OFF
//
//  The page sends the FULL editable state (freight, tax, every order
//  comment, every line comment). Under the lock this program:
//    1. checks the version token still matches (else 409 reload)
//    2. checks the order is still status S (ORD033 sets I)
//    3. compares the request with the database and writes only what
//       differs, one audit row per changed item, all in ONE commit.
//  Lock and unlock run in this one request, so in the same IWS job.
//
//  Comments are rewritten the OER012 way: delete the set, insert it
//  again numbered 10, 20, 30... Blank comments are kept (spacers).
//
//  Library list of the IWS service must include RPCLIB: OERLKSO opens
//  OEPLK01 unqualified.
//
//  DEV QUALIFIERS: PRJ260221.OEPSEVER and PRJ260221.OEPSEAUD while on
//  Dev3. Change at promotion -- versionNow() and writeAudit().
//
//  KEEP IN SYNC: freightReason() repeats the OEPSEINQ freight gate.
//
//  Compile:
//    CRTSQLRPGI OBJ(PRJ260221/OEPSEUPD)
//               SRCSTMF('/home/JFONDA/dev/ordereditportal/qrpglesrc/OEPSEUPD.sqlrpgle')
//               CVTCCSID(*JOB) OBJTYPE(*PGM) COMMIT(*CHG) DBGVIEW(*SOURCE)
// =====================================================================

ctl-opt dftactgrp(*no) actgrp(*new)
        option(*srcstmt: *nodebugio: *noshowcpy)
        decedit('0.') datfmt(*iso)
        pgminfo(*pcml: *module: *dclcase);

// ---------------------------------------------------------------------
//  Constants -- same limits as OEPSEINQ
// ---------------------------------------------------------------------
dcl-c MAX_ORDCMT    100;
dcl-c MAX_LINECMT   1000;
dcl-c MAX_PER_LINE  100;            // OER012 subfile limit
dcl-c MAX_LINES     200;
dcl-c MAX_FREIGHT   999.99;         // OER043 cap
dcl-c SERVICE_UPD   'Order Edit Update';
dcl-c LMUSER        'WEBEDIT';      // HLMUSR is 8 chars; real user is in OEPSEAUD
dcl-c VALID_TYPES   ' FHBSDA';      // OER012 S06EDT

// ---------------------------------------------------------------------
//  Request body (input source *NONE). LENGTH before each array.
// ---------------------------------------------------------------------
dcl-ds orderCmt_t qualified template;
  text              char(60);
  type              char(1);
end-ds;

dcl-ds lineCmt_t qualified template;
  seq               char(4);
  text              char(25);
  type              char(1);
end-ds;

dcl-ds request_t qualified template;
  version               char(64);
  freight               packed(7:2);
  tax                   packed(9:2);
  orderComments_LENGTH  int(10);
  orderComments         likeds(orderCmt_t) dim(MAX_ORDCMT);
  lineComments_LENGTH   int(10);
  lineComments          likeds(lineCmt_t)  dim(MAX_LINECMT);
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
// ---------------------------------------------------------------------
dcl-pi OEPSEUPD;
  // --- input ---
  requestUser    char(10)  const;           // *TRANSPORT_METADATA REMOTE_USER
  orderNbr       char(10)  const;           // *QUERY_PARAM
  request        likeds(request_t) const;   // body
  // --- output ---
  status         likeds(status_t);
  changes        int(10);                   // items changed (0 = nothing to save)
end-pi;

// ---------------------------------------------------------------------
//  OERLKSO -- lock/unlock on SO number (OER043W uses the same calls)
// ---------------------------------------------------------------------
dcl-pr SONOLock extpgm('RPCOBJ/OERLKSO');
  operation  char(8)      const;
  sono       packed(5:0);
  jobName    char(10);
  jobUser    char(10);
  jobNbr     char(6);
end-pr;

// ---------------------------------------------------------------------
//  Current state (read under the lock)
// ---------------------------------------------------------------------
dcl-ds hdr qualified;
  status      char(1);
  class       char(2);
  terms       char(2);
  prepaidCode char(1);
  carrierNbr  char(3);
  freight     packed(7:2);
  sono        packed(5:0);
  customer    char(6);
  billTo      char(6);
end-ds;

dcl-ds curOc likeds(orderCmt_t) dim(MAX_ORDCMT);
dcl-s  curOcCount int(10);
dcl-ds curLc likeds(lineCmt_t)  dim(MAX_LINECMT);
dcl-s  curLcCount int(10);

dcl-s  taxCount   int(10);
dcl-s  taxSeq     char(4);
dcl-s  taxAmt     packed(9:2);

// ---------------------------------------------------------------------
//  Work fields
// ---------------------------------------------------------------------
dcl-s wInput    varchar(10);
dcl-s wOrder    char(8);
dcl-s wCount    int(10);
dcl-s lockSono  packed(5:0);
dcl-s lockJob   char(10);
dcl-s lockUser  char(10);
dcl-s lockNbr   char(6);
dcl-s locked    ind inz(*off);

exec sql SET OPTION
    commit    = *chg,
    closqlcsr = *endmod,
    naming    = *sql,
    datfmt    = *iso;

// =====================================================================
//  Main
// =====================================================================
clear status;
changes = 0;

// ---- authority: edit right required --------------------------------
wCount = 0;
exec sql
  SELECT COUNT(*) INTO :wCount
    FROM RPCLIB.WEBSVCACC
   WHERE USERID     = UPPER(:requestUser)
     AND WEBSERVICE = :SERVICE_UPD;
if SQLCODE < 0 or wCount = 0;
  setStatus(401 : 'OEP0401' : 'Not authorised to change orders.');
  return;
endif;

// ---- order number ---------------------------------------------------
wInput = %trim(orderNbr);
if %len(wInput) <> 8 or %check('0123456789' : wInput) > 0;
  setStatus(400 : 'OEP0400' : 'Order number must be 8 digits.');
  return;
endif;
wOrder = wInput;

// ---- request shape (no database needed) -----------------------------
if not requestShapeOk();
  return;
endif;

// ---- SO number for the lock ------------------------------------------
exec sql
  SELECT HSONO INTO :lockSono
    FROM RPCLIB.ORHEADLA
   WHERE HORDR# = :wOrder
   FETCH FIRST 1 ROW ONLY;
if SQLCODE = 100;
  setStatus(404 : 'OEP0404' : 'Order ' + wOrder + ' not found.');
  return;
elseif SQLCODE < 0;
  sqlFail('reading order header');
  return;
endif;

// ---- lock -------------------------------------------------------------
monitor;
  SONOLock('*LOCK' : lockSono : lockJob : lockUser : lockNbr);
on-error;
  setStatus(500 : 'OEP0502' : 'Could not call the order lock (OERLKSO).');
  return;
endmon;

if lockSono < 0;
  setStatus(409 : 'OEP0423'
          : 'Order is in use by ' + %trim(lockUser) + ' ('
            + %trim(lockNbr) + '/' + %trim(lockUser) + '/' + %trim(lockJob)
            + '). Try again shortly.');
  return;
endif;
locked = *on;

// ---- everything else runs with the lock held; always unlocked below --
monitor;
  saveUnderLock();
on-error;
  exec sql ROLLBACK;
  setStatus(500 : 'OEP0503' : 'Unexpected error while saving. Nothing was changed.');
  changes = 0;
endmon;

// Anything not committed by a successful save is discarded.
if status.message.ID <> 'OEP0000';
  exec sql ROLLBACK;
endif;

SONOLock('*UNLOCK' : lockSono : lockJob : lockUser : lockNbr);
locked = *off;

return;

// =====================================================================
//  saveUnderLock - version and status checks, compare, write, commit
// =====================================================================
dcl-proc saveUnderLock;
  dcl-s doFreight   ind inz(*off);
  dcl-s doTax       ind inz(*off);
  dcl-s doOc        ind inz(*off);
  dcl-s seqs        char(4) dim(MAX_LINES);
  dcl-s seqCount    int(10);
  dcl-s seqChanged  ind dim(MAX_LINES);
  dcl-s i           int(10);
  dcl-s reason      varchar(40);
  dcl-s nowTs       timestamp;
  dcl-s lmDate      packed(6:0);
  dcl-s lmTime      packed(6:0);
  dcl-s lmCent      packed(2:0);

  // ---- version: has anyone changed the order since it was loaded? ----
  if versionNow() <> request.version;
    setStatus(409 : 'OEP0409'
            : 'The order was changed since you loaded it. Reload and re-apply your edits.');
    return;
  endif;

  // ---- current state ----
  if not readCurrent();
    return;
  endif;

  if hdr.status <> 'S';
    setStatus(409 : 'OEP0410'
            : 'Order is now in status ' + hdr.status
              + ' (invoiced or moved on). Nothing was changed.');
    return;
  endif;

  // ---- freight ----
  if request.freight <> hdr.freight;
    reason = freightReason();
    if reason <> '';
      setStatus(400 : 'OEP0411' : 'Freight cannot be changed: ' + reason + '.');
      return;
    endif;
    doFreight = *on;
  endif;

  // ---- tax ----
  if taxCount = 0 and request.tax <> 0;
    setStatus(400 : 'OEP0412' : 'This order has no tax line to change.');
    return;
  endif;
  if taxCount >= 1 and request.tax <> taxAmt;
    if hdr.class = '10';
      setStatus(400 : 'OEP0412' : 'Tax cannot be changed on an e-store order.');
      return;
    endif;
    if taxCount > 1;
      setStatus(400 : 'OEP0412' : 'Tax cannot be changed: more than one tax line.');
      return;
    endif;
    doTax = *on;
  endif;

  // ---- comment types: valid OER012 types, or one already on the order ----
  if not typesOk();
    return;
  endif;

  // ---- line comment seqs must be real, non-tax lines ----
  if not lineSeqsOk();
    return;
  endif;

  // ---- order comments changed? ----
  doOc = not sameOrderComments();

  // ---- line comments changed? per line ----
  seqCount = collectSeqs(seqs);
  for i = 1 to seqCount;
    seqChanged(i) = not sameLineComments(seqs(i));
  endfor;

  // ---- anything to do? ----
  changes = 0;
  if doFreight;
    changes += 1;
  endif;
  if doTax;
    changes += 1;
  endif;
  if doOc;
    changes += 1;
  endif;
  for i = 1 to seqCount;
    if seqChanged(i);
      changes += 1;
    endif;
  endfor;

  if changes = 0;
    setStatus(200 : 'OEP0001' : 'No changes to save.');
    return;
  endif;

  // ---- write: audit first, then data, one commit ----
  nowTs  = %timestamp();
  lmCent = %div(%subdt(%date(nowTs) : *years) : 100);
  lmDate = %dec(%char(%date(nowTs) : *ymd0) : 6 : 0);      // YYMMDD (VERIFY)
  lmTime = %dec(%char(%time(nowTs) : *hms0) : 6 : 0);      // HHMMSS

  if doFreight;
    if not writeAudit('    ' : 'FREIGHT' : %char(hdr.freight) : %char(request.freight));
      return;
    endif;
  endif;

  if doTax;
    if not writeAudit(taxSeq : 'TAX' : %char(taxAmt) : %char(request.tax));
      return;
    endif;
    exec sql
      UPDATE RPCLIB.ORLINELA
         SET LEXTAM = :request.tax
       WHERE LORDR# = :wOrder
         AND LSEQN# = :taxSeq;
    if SQLCODE <> 0;
      failWrite('tax line');
      return;
    endif;
  endif;

  if doOc;
    if not writeAudit('    ' : 'ORDCMT' : ocJson(curOc : curOcCount)
                      : ocJson(request.orderComments : request.orderComments_LENGTH));
      return;
    endif;
    if not rewriteOrderComments();
      return;
    endif;
  endif;

  for i = 1 to seqCount;
    if seqChanged(i);
      if not writeAudit(seqs(i) : 'LINECMT'
                        : lcJson(curLc : curLcCount : seqs(i))
                        : lcJson(request.lineComments
                                 : request.lineComments_LENGTH : seqs(i)));
        return;
      endif;
      if not rewriteLineComments(seqs(i));
        return;
      endif;
    endif;
  endfor;

  // Header last: freight (if changed) and the last-maintained stamp.
  // HCLASS '10' never gets here with doFreight (freightReason refuses).
  if doFreight;
    exec sql
      UPDATE RPCLIB.ORHEADLA
         SET HPPAMT = :request.freight,
             HLMUSR = :LMUSER, HLMDTE = :lmDate,
             HLMTIM = :lmTime, HLMDCN = :lmCent
       WHERE HORDR# = :wOrder;
  else;
    exec sql
      UPDATE RPCLIB.ORHEADLA
         SET HLMUSR = :LMUSER, HLMDTE = :lmDate,
             HLMTIM = :lmTime, HLMDCN = :lmCent
       WHERE HORDR# = :wOrder;
  endif;
  if SQLCODE <> 0;
    failWrite('order header');
    return;
  endif;

  exec sql COMMIT;
  if SQLCODE < 0;
    failWrite('commit');
    return;
  endif;

  setStatus(200 : 'OEP0000' : 'Saved ' + %char(changes) + ' change(s).');
end-proc;

// =====================================================================
//  requestShapeOk - limits and ranges that need no database
// =====================================================================
dcl-proc requestShapeOk;
  dcl-pi *n ind end-pi;

  if request.orderComments_LENGTH < 0
     or request.orderComments_LENGTH > MAX_ORDCMT
     or request.lineComments_LENGTH < 0
     or request.lineComments_LENGTH > MAX_LINECMT;
    setStatus(400 : 'OEP0420' : 'Too many comments in the request.');
    return *off;
  endif;

  if request.freight < 0 or request.freight > MAX_FREIGHT;
    setStatus(400 : 'OEP0402' : 'Freight must be between 0.00 and 999.99.');
    return *off;
  endif;

  if request.tax < 0;
    setStatus(400 : 'OEP0403' : 'Tax cannot be negative.');
    return *off;
  endif;

  if %len(%trim(request.version)) <> 64;
    setStatus(400 : 'OEP0404' : 'Missing order version. Reload the order.');
    return *off;
  endif;

  return *on;
end-proc;

// =====================================================================
//  versionNow - token as of now (same UDF OEPSEINQ used)
// =====================================================================
dcl-proc versionNow;
  dcl-pi *n char(64) end-pi;
  dcl-s v char(64);

  exec sql VALUES PRJ260221.OEPSEVER(:wOrder) INTO :v;
  if SQLCODE < 0;
    return *all'?';            // never matches -> 409 reload
  endif;
  return v;
end-proc;

// =====================================================================
//  readCurrent - header, tax line, comments as they are now
// =====================================================================
dcl-proc readCurrent;
  dcl-pi *n ind end-pi;

  exec sql
    SELECT HSTATS, HCLASS, HTERMS, HPRPCD, HSHVIA, HPPAMT, HSONO, HCUST#, HBILL#
      INTO :hdr
      FROM RPCLIB.ORHEADLA
     WHERE HORDR# = :wOrder
     FETCH FIRST 1 ROW ONLY;
  if SQLCODE <> 0;
    sqlFail('reading order header');
    return *off;
  endif;

  taxCount = 0;
  exec sql
    SELECT COUNT(*) INTO :taxCount
      FROM RPCLIB.ORLINELA
     WHERE LORDR# = :wOrder AND LDELCD <> 'D' AND LGRPCD = '40'
       AND (LSALCD = '2220' OR LSALCD BETWEEN '2301' AND '2356');
  if taxCount >= 1;
    exec sql
      SELECT LSEQN#, LEXTAM INTO :taxSeq, :taxAmt
        FROM RPCLIB.ORLINELA
       WHERE LORDR# = :wOrder AND LDELCD <> 'D' AND LGRPCD = '40'
         AND (LSALCD = '2220' OR LSALCD BETWEEN '2301' AND '2356')
       ORDER BY LSEQN#
       FETCH FIRST 1 ROW ONLY;
  endif;

  clear curOc;
  curOcCount = 0;
  exec sql
    DECLARE ocCsr CURSOR FOR
    SELECT OCCOM, OCTYP FROM RPCLIB.OELOC01A
     WHERE OCORD = :wOrder ORDER BY OCLIN#;
  exec sql OPEN ocCsr;
  exec sql FETCH NEXT FROM ocCsr FOR :MAX_ORDCMT ROWS INTO :curOc;
  if SQLCODE < 0;
    sqlFail('reading order comments');
    exec sql CLOSE ocCsr;
    return *off;
  endif;
  curOcCount = SQLER3;
  exec sql CLOSE ocCsr;

  clear curLc;
  curLcCount = 0;
  exec sql
    DECLARE lcCsr CURSOR FOR
    SELECT LCSEQ, LCCOM, LCTYP FROM RPCLIB.OELLC01A
     WHERE LCORD = :wOrder ORDER BY LCSEQ, LCLIN#;
  exec sql OPEN lcCsr;
  exec sql FETCH NEXT FROM lcCsr FOR :MAX_LINECMT ROWS INTO :curLc;
  if SQLCODE < 0;
    sqlFail('reading line comments');
    exec sql CLOSE lcCsr;
    return *off;
  endif;
  curLcCount = SQLER3;
  exec sql CLOSE lcCsr;

  return *on;
end-proc;

// =====================================================================
//  freightReason - '' when freight may change (KEEP IN SYNC: OEPSEINQ)
// =====================================================================
dcl-proc freightReason;
  dcl-pi *n varchar(40) end-pi;
  dcl-s ups char(1);
  dcl-s frc char(1);

  select;
    when hdr.class = '10';
      return 'e-store order';
    when hdr.terms = 'S ';
      return 'terms S';
    when hdr.prepaidCode = 'Y' or hdr.prepaidCode = 'X';
      return 'prepaid code ' + hdr.prepaidCode;
  endsl;

  exec sql
    SELECT CFLUPS, CFLFRC INTO :ups, :frc
      FROM RPCLIB."O.CARIER"
     WHERE SHVIA = :hdr.carrierNbr
     FETCH FIRST 1 ROW ONLY;
  if SQLCODE <> 0;
    return 'carrier ' + hdr.carrierNbr + ' not found';
  endif;
  if ups <> 'Y' or frc = 'Y';
    return 'carrier does not add freight';
  endif;
  return '';
end-proc;

// =====================================================================
//  typesOk - every type is a valid OER012 type or already on the order
// =====================================================================
dcl-proc typesOk;
  dcl-pi *n ind end-pi;
  dcl-s i int(10);
  dcl-s t char(1);

  for i = 1 to request.orderComments_LENGTH;
    t = request.orderComments(i).type;
    if %scan(t : VALID_TYPES) = 0 and not typeOnOrder(t);
      setStatus(400 : 'OEP0405' : 'Invalid comment type "' + t + '".');
      return *off;
    endif;
  endfor;
  for i = 1 to request.lineComments_LENGTH;
    t = request.lineComments(i).type;
    if %scan(t : VALID_TYPES) = 0 and not typeOnOrder(t);
      setStatus(400 : 'OEP0405' : 'Invalid comment type "' + t + '".');
      return *off;
    endif;
  endfor;
  return *on;
end-proc;

dcl-proc typeOnOrder;
  dcl-pi *n ind;
    t char(1) const;
  end-pi;
  dcl-s i int(10);

  for i = 1 to curOcCount;
    if curOc(i).type = t;
      return *on;
    endif;
  endfor;
  for i = 1 to curLcCount;
    if curLc(i).type = t;
      return *on;
    endif;
  endfor;
  return *off;
end-proc;

// =====================================================================
//  lineSeqsOk - each line comment belongs to a real, non-tax line,
//               and no line ends up with more than OER012 allows
// =====================================================================
dcl-proc lineSeqsOk;
  dcl-pi *n ind end-pi;
  dcl-s i     int(10);
  dcl-s j     int(10);
  dcl-s n     int(10);
  dcl-s seq   char(4);
  dcl-s found int(10);

  for i = 1 to request.lineComments_LENGTH;
    seq = request.lineComments(i).seq;

    // comments for this line in the request (OER012 allows 100)
    n = 0;
    for j = 1 to request.lineComments_LENGTH;
      if request.lineComments(j).seq = seq;
        n += 1;
      endif;
    endfor;
    if n > MAX_PER_LINE;
      setStatus(400 : 'OEP0406' : 'Line ' + seq + ' has more than 100 comments.');
      return *off;
    endif;

    found = 0;
    exec sql
      SELECT COUNT(*) INTO :found
        FROM RPCLIB.ORLINELA
       WHERE LORDR# = :wOrder AND LSEQN# = :seq AND LDELCD <> 'D'
         AND NOT (LGRPCD = '40'
                  AND (LSALCD = '2220' OR LSALCD BETWEEN '2301' AND '2356'));
    if SQLCODE < 0 or found = 0;
      setStatus(400 : 'OEP0407' : 'Line ' + seq + ' is not on this order.');
      return *off;
    endif;
  endfor;
  return *on;
end-proc;

// =====================================================================
//  sameOrderComments - request list equals current list, in order
// =====================================================================
dcl-proc sameOrderComments;
  dcl-pi *n ind end-pi;
  dcl-s i int(10);

  if request.orderComments_LENGTH <> curOcCount;
    return *off;
  endif;
  for i = 1 to curOcCount;
    if request.orderComments(i).text <> curOc(i).text
       or request.orderComments(i).type <> curOc(i).type;
      return *off;
    endif;
  endfor;
  return *on;
end-proc;

// =====================================================================
//  collectSeqs - every line seq that has comments now or in the request
// =====================================================================
dcl-proc collectSeqs;
  dcl-pi *n int(10);
    seqs char(4) dim(MAX_LINES);
  end-pi;
  dcl-s n int(10) inz(0);
  dcl-s i int(10);

  for i = 1 to curLcCount;
    n = addSeq(seqs : n : curLc(i).seq);
  endfor;
  for i = 1 to request.lineComments_LENGTH;
    n = addSeq(seqs : n : request.lineComments(i).seq);
  endfor;
  return n;
end-proc;

dcl-proc addSeq;
  dcl-pi *n int(10);
    seqs char(4) dim(MAX_LINES);
    n    int(10) value;
    seq  char(4) const;
  end-pi;

  if n > 0 and %lookup(seq : seqs : 1 : n) > 0;
    return n;
  endif;
  if n < MAX_LINES;
    n += 1;
    seqs(n) = seq;
  endif;
  return n;
end-proc;

// =====================================================================
//  sameLineComments - request comments for seq equal current, in order
// =====================================================================
dcl-proc sameLineComments;
  dcl-pi *n ind;
    seq char(4) const;
  end-pi;
  dcl-s i int(10);
  dcl-s r int(10) inz(0);
  dcl-s c int(10) inz(0);
  dcl-s nr int(10) inz(0);
  dcl-s nc int(10) inz(0);

  for i = 1 to request.lineComments_LENGTH;
    if request.lineComments(i).seq = seq;
      nr += 1;
    endif;
  endfor;
  for i = 1 to curLcCount;
    if curLc(i).seq = seq;
      nc += 1;
    endif;
  endfor;
  if nr <> nc;
    return *off;
  endif;

  // walk both lists in step, comparing the n-th comment of this seq
  for i = 1 to nr;
    r = nextOfSeq(seq : r : *on);
    c = nextOfSeq(seq : c : *off);
    if request.lineComments(r).text <> curLc(c).text
       or request.lineComments(r).type <> curLc(c).type;
      return *off;
    endif;
  endfor;
  return *on;
end-proc;

dcl-proc nextOfSeq;
  dcl-pi *n int(10);
    seq       char(4) const;
    after     int(10) value;
    inRequest ind     value;
  end-pi;
  dcl-s i int(10);

  if inRequest;
    for i = after + 1 to request.lineComments_LENGTH;
      if request.lineComments(i).seq = seq;
        return i;
      endif;
    endfor;
  else;
    for i = after + 1 to curLcCount;
      if curLc(i).seq = seq;
        return i;
      endif;
    endfor;
  endif;
  return 0;
end-proc;

// =====================================================================
//  rewriteOrderComments - delete all, insert request list 10, 20, ...
// =====================================================================
dcl-proc rewriteOrderComments;
  dcl-pi *n ind end-pi;
  dcl-s i    int(10);
  dcl-s lin  packed(4:0);
  dcl-s ord5 char(5);
  dcl-s txt  char(60);
  dcl-s typ  char(1);

  ord5 = %subst(wOrder : 4 : 5);

  exec sql DELETE FROM RPCLIB.OELOC01A WHERE OCORD = :wOrder;
  if SQLCODE < 0;
    failWrite('order comments (delete)');
    return *off;
  endif;

  for i = 1 to request.orderComments_LENGTH;
    lin = i * 10;
    txt = request.orderComments(i).text;
    typ = request.orderComments(i).type;
    exec sql
      INSERT INTO RPCLIB.OEPOC01
             (OCORD5, OCSTA, OCSCS, OCBCS, OCCOM, OCTYP, OCLIN#, OCORD)
      VALUES (:ord5, :hdr.status, :hdr.customer, :hdr.billTo,
              :txt, :typ, :lin, :wOrder);
    if SQLCODE < 0;
      failWrite('order comment ' + %char(i));
      return *off;
    endif;
  endfor;
  return *on;
end-proc;

// =====================================================================
//  rewriteLineComments - same for one line, fields as OER012 sets them
// =====================================================================
dcl-proc rewriteLineComments;
  dcl-pi *n ind;
    seq char(4) const;
  end-pi;
  dcl-s i    int(10);
  dcl-s lin  packed(4:0) inz(0);
  dcl-s ord5 char(5);
  dcl-s item char(8);
  dcl-s lsts char(1);
  dcl-s cust char(6);
  dcl-s bill char(6);
  dcl-s txt  char(25);
  dcl-s typ  char(1);

  ord5 = %subst(wOrder : 4 : 5);

  exec sql
    SELECT LITEM#, LSTATS, LCUST#, LBILL#
      INTO :item, :lsts, :cust, :bill
      FROM RPCLIB.ORLINELA
     WHERE LORDR# = :wOrder AND LSEQN# = :seq
     FETCH FIRST 1 ROW ONLY;
  if SQLCODE <> 0;
    failWrite('line ' + seq + ' (read)');
    return *off;
  endif;

  exec sql DELETE FROM RPCLIB.OELLC01A WHERE LCORD = :wOrder AND LCSEQ = :seq;
  if SQLCODE < 0;
    failWrite('line ' + seq + ' comments (delete)');
    return *off;
  endif;

  for i = 1 to request.lineComments_LENGTH;
    if request.lineComments(i).seq <> seq;
      iter;
    endif;
    lin += 10;
    txt = request.lineComments(i).text;
    typ = request.lineComments(i).type;
    exec sql
      INSERT INTO RPCLIB.OEPLC01
             (LCORD5, LCSEQ, LCITM, LCSTA, LCSCS, LCBCS, LCCOM, LCTYP, LCLIN#, LCORD)
      VALUES (:ord5, :seq, :item, :lsts, :cust, :bill, :txt, :typ, :lin, :wOrder);
    if SQLCODE < 0;
      failWrite('line ' + seq + ' comment');
      return *off;
    endif;
  endfor;
  return *on;
end-proc;

// =====================================================================
//  writeAudit - one row in OEPSEAUD (same commit as the data)
// =====================================================================
dcl-proc writeAudit;
  dcl-pi *n ind;
    seq     char(4)          const;
    field   varchar(20)      const;
    before  varchar(16000)   const;
    after   varchar(16000)   const;
  end-pi;
  dcl-s user varchar(128);

  user = %trim(requestUser);
  exec sql
    INSERT INTO PRJ260221.OEPSEAUD
           (AUD_USER, AUD_ORDER, AUD_SEQ, AUD_FIELD, AUD_BEFORE, AUD_AFTER, AUD_STATUS)
    VALUES (:user, :wOrder, :seq, :field, :before, :after, 'C');
  if SQLCODE < 0;
    failWrite('audit log');
    return *off;
  endif;
  return *on;
end-proc;

// =====================================================================
//  ocJson / lcJson - comment lists as one JSON array for the audit
// =====================================================================
dcl-proc ocJson;
  dcl-pi *n varchar(16000);
    list  likeds(orderCmt_t) dim(MAX_ORDCMT) const;
    count int(10) const;
  end-pi;
  dcl-s json varchar(16000) inz('[');
  dcl-s i   int(10);

  for i = 1 to count;
    if i > 1;
      json += ',';
    endif;
    json += '{"text":"' + jsonEsc(%trimr(list(i).text))
         + '","type":"' + jsonEsc(list(i).type) + '"}';
  endfor;
  return json + ']';
end-proc;

dcl-proc lcJson;
  dcl-pi *n varchar(16000);
    list  likeds(lineCmt_t) dim(MAX_LINECMT) const;
    count int(10) const;
    seq   char(4) const;
  end-pi;
  dcl-s json  varchar(16000) inz('[');
  dcl-s i     int(10);
  dcl-s first ind inz(*on);

  for i = 1 to count;
    if list(i).seq <> seq;
      iter;
    endif;
    if not first;
      json += ',';
    endif;
    first = *off;
    json += '{"text":"' + jsonEsc(%trimr(list(i).text))
         + '","type":"' + jsonEsc(list(i).type) + '"}';
  endfor;
  return json + ']';
end-proc;

dcl-proc jsonEsc;
  dcl-pi *n varchar(200);
    s varchar(200) const;
  end-pi;
  return %scanrpl('"' : '\"' : %scanrpl('\' : '\\' : s));
end-proc;

// =====================================================================
//  Status helpers
// =====================================================================
dcl-proc setStatus;
  dcl-pi *n;
    code int(10)      const;
    id   char(7)      const;
    text varchar(200) const;
  end-pi;
  status.code         = code;
  status.message.ID   = id;
  status.message.text = text;
end-proc;

dcl-proc sqlFail;
  dcl-pi *n;
    what varchar(40) const;
  end-pi;
  setStatus(500 : 'OEP0500' : 'Error ' + what + ' (SQLSTATE ' + SQLSTATE + ').');
end-proc;

// failWrite: roll back everything written so far, report 500
dcl-proc failWrite;
  dcl-pi *n;
    what varchar(40) const;
  end-pi;
  dcl-s st char(5);

  st = SQLSTATE;
  exec sql ROLLBACK;
  changes = 0;
  setStatus(500 : 'OEP0501' : 'Could not save ' + what + ' (SQLSTATE ' + st
                            + '). Nothing was changed.');
end-proc;
