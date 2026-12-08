**free
// =====================================================================
//  OEPSETST  -  Spike: does IWS on RestSrv01 pass a JSON request body
//               (with an array) into an RPG program?
//  Project : Post-Ship Order Edit (260221)   -- THROWAWAY, not promoted
//  Source  : ordereditportal/test/OEPSETST.rpgle
//
//  Same input shape OEPSEUPD will use: version + freight + an array of
//  comments with its LENGTH field. Echoes back what arrived.
//
//  Compile:
//    CRTBNDRPG PGM(PRJ260221/OEPSETST)
//              SRCSTMF('/home/JFONDA/dev/ordereditportal/test/OEPSETST.rpgle')
//              DBGVIEW(*SOURCE)
// =====================================================================

ctl-opt dftactgrp(*no) actgrp(*new)
        option(*srcstmt: *nodebugio)
        pgminfo(*pcml: *module: *dclcase);

dcl-c MAX_CMT 100;

dcl-ds cmt_t qualified template;
  text  char(60);
  type  char(1);
end-ds;

// Request body: ONE structure, deployed with "Wrap input parameters"
// UNCHECKED so requestUser/orderNbr keep their own (trusted) sources.
// LENGTH sits immediately before its array, as in the output.
dcl-ds request_t qualified template;
  version               char(64);
  freight               packed(7:2);
  orderComments_LENGTH  int(10);
  orderComments         likeds(cmt_t) dim(MAX_CMT);
end-ds;

dcl-ds status_t qualified template;
  code           int(10);
  dcl-ds message;
    ID           char(7);
    text         char(100);
  end-ds;
end-ds;

dcl-pi OEPSETST;
  // --- input: metadata / query ---
  requestUser           char(10)  const;     // *TRANSPORT_METADATA REMOTE_USER
  orderNbr              char(10)  const;     // *QUERY_PARAM
  // --- input: request body (input source *NONE) ---
  request               likeds(request_t) const;
  // --- output ---
  status                likeds(status_t);
  echoUser              char(10);
  echoOrder             char(10);
  echoVersion           char(64);
  echoFreight           packed(7:2);
  echoCount             int(10);
  echoComments_LENGTH   int(10);
  echoComments          likeds(cmt_t) dim(MAX_CMT);
end-pi;

dcl-s i int(10);

clear status;
clear echoComments;

echoUser    = requestUser;
echoOrder   = orderNbr;
echoVersion = request.version;
echoFreight = request.freight;
echoCount   = request.orderComments_LENGTH;

echoComments_LENGTH = request.orderComments_LENGTH;
if echoComments_LENGTH < 0 or echoComments_LENGTH > MAX_CMT;
  echoComments_LENGTH = 0;
endif;

for i = 1 to echoComments_LENGTH;
  echoComments(i) = request.orderComments(i);
endfor;

status.code         = 200;
status.message.ID   = 'OEP0000';
status.message.text = 'Body received';

return;
