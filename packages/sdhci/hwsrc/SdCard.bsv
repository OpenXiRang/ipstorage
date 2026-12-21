package SdCard;

// Synthesizable SD/SDIO Card Target (CMD0/5/8/55+ACMD41/2/3/7/12/13/17/18/24/25/52/53).

import Vector::*;
import RegIf::*;
import SdFrame::*;

interface SdCardPins;
  (* always_ready, result = "card_cmd_o" *)  method Bit#(1) cmdO;
  (* always_ready, result = "card_cmd_oe" *) method Bit#(1) cmdOe;
  (* always_ready, result = "card_dat_o" *)  method Bit#(4) datO;
  (* always_ready, result = "card_dat_oe" *) method Bit#(1) datOe;
  (* always_ready, always_enabled, prefix = "" *)
  method Action card_in((* port = "card_clk_i" *) Bit#(1) clk,
                        (* port = "card_cmd_i" *) Bit#(1) cmd,
                        (* port = "card_dat_i" *) Bit#(4) dat);
endinterface

interface SdCardTargetIfc;
  interface SdCardPins pins;
  method Action ctrl(Bool en, Bool sdioEn, Bool irqAssert, Bit#(32) ocr, Bit#(32) fn0Cis, Bit#(12) blkBytes, Bool wide4);
  method Bit#(6)  lastCmd;
  method Bit#(8)  cmdCnt;
  method Bit#(1)  ioIrqSent;
  method Bit#(8)  blkCnt;
  method Bool     selected;
endinterface

typedef struct {
  UInt#(8)  len;
  Bit#(136) frame;
  UInt#(8)  busy;
} CardRspT deriving (Bits);

module mkSdCardTarget(SdCardTargetIfc);
  Wire#(Bit#(1))  ckIn     <- mkDWire(0);
  Wire#(Bit#(1))  cmdIn    <- mkDWire(1);
  Wire#(Bit#(4))  datIn    <- mkDWire(4'hF);
  Wire#(Bool)     enW      <- mkDWire(False);
  Wire#(Bool)     sdioW    <- mkDWire(False);
  Wire#(Bool)     irqW     <- mkDWire(False);
  Wire#(Bit#(32)) ocrW     <- mkDWire(32'hC0FF_8000);
  Wire#(Bit#(32)) cisW     <- mkDWire(32'h0012_0104);
  Wire#(Bit#(12)) blkW     <- mkDWire(12'd512);
  Wire#(Bool)     wideW    <- mkDWire(False);

  Reg#(Bit#(1))   ckPrev   <- mkReg(0);
  Reg#(Bool)      rxOn     <- mkReg(False);
  Reg#(UInt#(6))  rxCnt    <- mkReg(0);
  Reg#(Bit#(48))  rxSh     <- mkReg(0);
  Reg#(Bit#(7))   rxCrc    <- mkReg(0);
  Reg#(Bit#(136)) txSh     <- mkReg(0);
  Reg#(UInt#(8))  txLeft   <- mkReg(0);
  Reg#(UInt#(4))  txWait   <- mkReg(0);
  Reg#(CardRspT)  pend     <- mkReg(CardRspT { len: 0, frame: 0, busy: 0 });
  Reg#(UInt#(8))  busyLeft <- mkReg(0);
  Reg#(Bit#(1))   cmdOr    <- mkReg(1);
  Reg#(Bit#(1))   cmdOeR   <- mkReg(0);
  Reg#(Bool)      appCmd   <- mkReg(False);
  Reg#(Bit#(4))   cst      <- mkReg(0);
  Reg#(Bool)      selR     <- mkReg(False);
  Reg#(Bit#(6))   lastCmdR <- mkReg(0);
  Reg#(Bit#(8))   cmdCntR  <- mkReg(0);
  Reg#(Bit#(8))   blkCntR  <- mkReg(0);
  Reg#(Bit#(1))   ioIrqR   <- mkReg(0);

  Vector#(16, Reg#(Bit#(8))) fnRegs <- replicateM(mkReg(0));
  Reg#(Bit#(4096)) store   <- mkReg(0);
  Reg#(UInt#(2))   dPh     <- mkReg(0); // 0=idle, 1=send blk, 2=send tok
  Reg#(UInt#(2))   dNext   <- mkReg(0);
  Reg#(UInt#(13))  dCnt    <- mkReg(0);
  Reg#(Bit#(4096)) dSh     <- mkReg(0);
  Vector#(4, Reg#(Bit#(16))) dCrc <- replicateM(mkReg(0));
  Reg#(Bit#(4))    dTok    <- mkReg(0);
  Reg#(UInt#(4))   dWait   <- mkReg(0);
  Reg#(UInt#(8))   dBusyN  <- mkReg(0);
  Reg#(Bool)       dArmTx  <- mkReg(False);
  Reg#(Bool)       dMultiTx <- mkReg(False);
  Reg#(Bool)       dRxWant <- mkReg(False);
  Reg#(Bool)       dRxArm  <- mkReg(False);
  Reg#(Bool)       dRxOn   <- mkReg(False);
  Reg#(Bool)       dMultiRx <- mkReg(False);
  Reg#(Bool)       dIsIo   <- mkReg(False);
  Reg#(UInt#(13))  dRxCnt  <- mkReg(0);
  Reg#(Bit#(4096)) dRx     <- mkReg(0);
  Vector#(4, Reg#(Bit#(16))) dRxCrc   <- replicateM(mkReg(0));
  Vector#(4, Reg#(Bit#(16))) dRxField <- replicateM(mkReg(0));
  Reg#(Bit#(4))    datOr   <- mkReg(4'hF);
  Reg#(Bit#(1))    datOeR  <- mkReg(0);
  Reg#(UInt#(13))  actBits <- mkReg(4096);
  Reg#(UInt#(13))  actNibs <- mkReg(1024);

  function Bit#(7) c7Step(Bit#(7) c, Bit#(1) b);
    Bit#(1) fb = c[6] ^ b;
    return {c[5:0], 1'b0} ^ (fb == 1 ? 7'h09 : 0);
  endfunction

  function Bit#(16) c16Step(Bit#(16) c, Bit#(1) b);
    Bit#(1) fb = c[15] ^ b;
    return {c[14:0], 1'b0} ^ (fb == 1 ? 16'h1021 : 0);
  endfunction

  function Bit#(7) c7Ser(Bit#(40) x);
    Bit#(7) c = 0;
    for (Integer i = 39; i >= 0; i = i - 1) c = c7Step(c, x[i]);
    return c;
  endfunction

  function Bit#(136) mkR48(Bit#(6) idx, Bit#(32) body);
    Bit#(40) h = {2'b00, idx, body};
    return {h, c7Ser(h), 1'b1, 88'b0};
  endfunction

  function Bit#(32) r1Word(Bit#(4) s, Bool app) =
    zeroExtend({s, 1'b1, 2'b00, app ? 1'b1 : 1'b0, 5'b00000});

  Bit#(128) cid = 128'h0353_4453_4330_3447_8012_3456_7801_4A01;

  rule card_step;
    Bit#(1) ck = ckIn;
    ckPrev <= ck;
    if (!enW) begin
      cmdOeR   <= 0;
      cmdOr    <= 1;
      datOeR   <= 0;
      datOr    <= 4'hF;
      rxOn     <= False;
      txLeft   <= 0;
      txWait   <= 0;
      busyLeft <= 0;
      dPh      <= 0;
      dNext    <= 0;
      dWait    <= 0;
      dArmTx   <= False;
      dMultiTx <= False;
      dRxWant  <= False;
      dRxArm   <= False;
      dRxOn    <= False;
      dMultiRx <= False;
      selR     <= False;
      cst      <= 0;
      ioIrqR   <= 0;
    end else begin
      UInt#(8)   nBusyLeft = busyLeft;
      Bit#(8)    nBlkCnt   = blkCntR;
      UInt#(2)   nDPh      = dPh;
      UInt#(2)   nDNext    = dNext;
      Bit#(4096) nDSh      = dSh;
      Bit#(4)    nDTok     = dTok;
      UInt#(4)   nDWait    = dWait;
      Bool       nDRxArm   = dRxArm;
      Bool       nDRxOn    = dRxOn;
      Bit#(4)    nDatOr    = datOr;
      Bit#(1)    nDatOeR   = datOeR;
      Vector#(16, Bit#(8)) nFnRegs = newVector;
      for (Integer k = 0; k < 16; k = k + 1) nFnRegs[k] = fnRegs[k];
      // Assert async DAT[1] card interrupt when idle in 1-bit SDIO mode
      Bool idleDat = (dPh == 0 && !dRxOn && busyLeft == 0);
      if (idleDat && sdioW && irqW && !wideW) begin
        nDatOr  = 4'b1101;
        nDatOeR = 1;
        ioIrqR <= 1;
      end else if (idleDat) begin
        nDatOr  = 4'hF;
        nDatOeR = 0;
      end

      if (ck == 1 && ckPrev == 0) begin
        // ---- CMD channel ----
        if (txLeft > 0) begin
          cmdOeR <= 1;
          cmdOr  <= txSh[135];
          txSh   <= txSh << 1;
          txLeft <= txLeft - 1;
          if (txLeft == 1) begin
            nBusyLeft = pend.busy;
            if (dArmTx) begin
              dArmTx <= False;
              nDNext  = 1;
              nDWait  = 2;
            end
            if (dRxWant) begin
              dRxWant <= False;
              nDRxArm  = True;
            end
          end
        end else begin
          cmdOeR <= 0;
          cmdOr  <= 1;
          if (busyLeft > 0) begin
            nBusyLeft = busyLeft - 1;
            nDatOr    = 4'b1110;
            nDatOeR   = 1;
          end
          if (txWait > 0) begin
            txWait <= txWait - 1;
            if (txWait == 1) begin
              txSh   <= pend.frame;
              txLeft <= pend.len;
            end
          end else if (!rxOn) begin
            if (cmdIn == 0) begin
              rxOn  <= True;
              rxCnt <= 1;
              rxSh  <= 0;
              rxCrc <= c7Step(0, 0);
            end
          end else begin
            Bit#(48) nsh = {rxSh[46:0], cmdIn};
            rxSh  <= nsh;
            if (rxCnt < 40) rxCrc <= c7Step(rxCrc, cmdIn);
            rxCnt <= rxCnt + 1;
            if (rxCnt == 47) begin
              rxOn <= False;
              if (nsh[7:1] == rxCrc && nsh[0] == 1) begin
                Bit#(6)  idx = nsh[45:40];
                Bit#(32) arg = nsh[39:8];
                Bool wasApp = appCmd;
                lastCmdR <= idx;
                cmdCntR  <= cmdCntR + 1;
                appCmd   <= (idx == 55);

                CardRspT a = CardRspT { len: 0, frame: 0, busy: 0 };
                UInt#(13) bBits = (blkW == 0) ? 4096 : unpack({1'b0, blkW}) << 3;
                UInt#(13) bNibs = (blkW == 0) ? 1024 : unpack({1'b0, blkW}) << 1;

                case (idx)
                  0:  begin cst <= 0; selR <= False; dMultiTx <= False; dMultiRx <= False; nDPh = 0; end
                  5:  if (sdioW) a = CardRspT { len: 48, frame: {2'b00, 6'b111111, 1'b1, 3'b001, 4'b0, 24'hFF8000, 7'h7F, 1'b1, 88'b0}, busy: 0 };
                  8:  a = CardRspT { len: 48, frame: mkR48(8, zeroExtend(arg[11:0])), busy: 0 };
                  55: a = CardRspT { len: 48, frame: mkR48(55, r1Word(cst, True)), busy: 0 };
                  41: if (wasApp) begin cst <= 1; a = CardRspT { len: 48, frame: {2'b00, 6'b111111, ocrW, 7'h7F, 1'b1, 88'b0}, busy: 0 }; end
                  2:  begin cst <= 2; a = CardRspT { len: 136, frame: {2'b00, 6'b111111, cid[127:1], 1'b1}, busy: 0 }; end
                  3:  begin cst <= 3; a = CardRspT { len: 48, frame: mkR48(3, {16'h1234, 16'h0500}), busy: 0 }; end
                  7:  if (arg[31:16] == 16'h1234) begin cst <= 4; selR <= True; a = CardRspT { len: 48, frame: mkR48(7, r1Word(cst, False)), busy: 16 }; end
                  12: begin dMultiTx <= False; dMultiRx <= False; nDPh = 0; nDRxArm = False; nDRxOn = False; a = CardRspT { len: 48, frame: mkR48(12, r1Word(cst, False)), busy: 8 }; end
                  13: a = CardRspT { len: 48, frame: mkR48(13, r1Word(cst, False)), busy: 0 };
                  17, 18: begin
                    a = CardRspT { len: 48, frame: mkR48(idx, r1Word(cst, False)), busy: 0 };
                    dArmTx   <= True;
                    dMultiTx <= (idx == 18);
                    dIsIo    <= False;
                    nDSh      = store;
                    actBits  <= bBits;
                    actNibs  <= bNibs;
                  end
                  24, 25: begin
                    a = CardRspT { len: 48, frame: mkR48(idx, r1Word(cst, False)), busy: 0 };
                    dRxWant  <= True;
                    dMultiRx <= (idx == 25);
                    dIsIo    <= False;
                    actBits  <= bBits;
                    actNibs  <= bNibs;
                  end
                  52: if (sdioW) begin
                    // SDIO CMD52 Direct IO RW: [31] RW, [30:28] Fn, [27] RAW, [25:9] Addr, [7:0] WData
                    Bool isWr = (arg[31] == 1);
                    Bool isRaw = (arg[27] == 1);
                    Bit#(4) ra = arg[12:9];
                    Bit#(8) wv = arg[7:0];
                    Bit#(8) rdV = (ra == 0) ? cisW[7:0] : nFnRegs[ra];
                    if (isWr) begin
                      nFnRegs[ra] = wv;
                      rdV = isRaw ? wv : rdV;
                    end
                    a = CardRspT { len: 48, frame: mkR48(52, {16'h0000, 8'h10, rdV}), busy: 0 };
                  end
                  53: if (sdioW) begin
                    // SDIO CMD53 Extended IO RW: [31] RW, [26] OpCode, [8:0] Byte/Block count
                    Bool isWr = (arg[31] == 1);
                    Bit#(9) cnt = (arg[8:0] == 0) ? 9'd4 : arg[8:0];
                    UInt#(13) ioBits = unpack({4'b0, cnt}) << 3;
                    UInt#(13) ioNibs = unpack({4'b0, cnt}) << 1;
                    a = CardRspT { len: 48, frame: mkR48(53, {16'h0000, 8'h10, 8'h00}), busy: 0 };
                    dIsIo   <= True;
                    actBits <= ioBits;
                    actNibs <= ioNibs;
                    if (isWr) begin
                      dRxWant <= True;
                      dMultiRx <= False;
                    end else begin
                      dArmTx <= True;
                      dMultiTx <= False;
                      nDSh = { nFnRegs[0], nFnRegs[1], nFnRegs[2], nFnRegs[3], store[4063:0] };
                    end
                  end
                  default: noAction;
                endcase

                if (a.len > 0) begin
                  pend   <= a;
                  txWait <= 2;
                end
              end
            end
          end
        end

        // ---- DAT channel ----
        if (dPh == 1) begin
          UInt#(13) datN = wideW ? actNibs : actBits;
          UInt#(13) crcN = datN + 16;
          UInt#(13) endN = crcN + 1;
          nDatOeR = 1;
          if (dCnt == 0) begin
            nDatOr = wideW ? 4'b0000 : 4'b1110;
            for (Integer k = 0; k < 4; k = k + 1) dCrc[k] <= 0;
          end else if (dCnt <= datN) begin
            if (wideW) begin
              Bit#(4) nib = dSh[4095:4092];
              nDatOr = nib;
              for (Integer k = 0; k < 4; k = k + 1) dCrc[k] <= c16Step(dCrc[k], nib[k]);
              nDSh = dSh << 4;
            end else begin
              nDatOr = {3'b111, dSh[4095]};
              dCrc[0] <= c16Step(dCrc[0], dSh[4095]);
              nDSh = dSh << 1;
            end
          end else if (dCnt <= crcN) begin
            if (wideW) begin
              Bit#(4) cb = 0;
              for (Integer k = 0; k < 4; k = k + 1) begin
                cb[k] = dCrc[k][15];
                dCrc[k] <= dCrc[k] << 1;
              end
              nDatOr = cb;
            end else begin
              nDatOr = {3'b111, dCrc[0][15]};
              dCrc[0] <= dCrc[0] << 1;
            end
          end else if (dCnt == endN) begin
            nDatOr = 4'hF;
          end else begin
            nDatOr  = 4'hF;
            nDatOeR = 0;
            nBlkCnt = blkCntR + 1;
            if (dMultiTx) begin
              nDSh   = store;
              nDPh   = 0;
              nDNext = 1;
              nDWait = 2;
            end else begin
              nDPh = 0;
            end
          end
          dCnt <= dCnt + 1;
        end else if (dPh == 2) begin
          nDatOeR = 1;
          if (dCnt == 0) nDatOr = 4'b1110;
          else if (dCnt <= 4) begin
            nDatOr = {3'b111, dTok[3]};
            nDTok  = dTok << 1;
          end else begin
            nDatOr    = 4'hF;
            nDatOeR   = 0;
            nDPh      = 0;
            nBusyLeft = dBusyN;
            if (dMultiRx) nDRxArm = True;
          end
          dCnt <= dCnt + 1;
        end else if (dWait > 0) begin
          nDWait = dWait - 1;
          if (dWait == 1) begin
            nDPh  = dNext;
            dCnt <= 0;
          end
        end

        if (dRxArm && !dRxOn) begin
          Bool rxStart = wideW ? (datIn == 4'b0000) : (datIn[0] == 0);
          if (rxStart) begin
            nDRxOn  = True;
            dRxCnt <= 1;
            for (Integer k = 0; k < 4; k = k + 1) dRxCrc[k] <= 0;
          end
        end else if (dRxOn) begin
          UInt#(13) datN = wideW ? actNibs : actBits;
          UInt#(13) crcN = datN + 16;
          if (dRxCnt <= datN) begin
            if (wideW) begin
              dRx <= {dRx[4091:0], datIn};
              for (Integer k = 0; k < 4; k = k + 1) dRxCrc[k] <= c16Step(dRxCrc[k], datIn[k]);
            end else begin
              dRx <= {dRx[4094:0], datIn[0]};
              dRxCrc[0] <= c16Step(dRxCrc[0], datIn[0]);
            end
          end else if (dRxCnt <= crcN) begin
            if (wideW) begin
              for (Integer k = 0; k < 4; k = k + 1) dRxField[k] <= {dRxField[k][14:0], datIn[k]};
            end else begin
              dRxField[0] <= {dRxField[0][14:0], datIn[0]};
            end
          end else begin
            nDRxOn  = False;
            nDRxArm = False;
            Bool crcOk = wideW
              ? (dRxField[0] == dRxCrc[0] && dRxField[1] == dRxCrc[1] && dRxField[2] == dRxCrc[2] && dRxField[3] == dRxCrc[3])
              : (dRxField[0] == dRxCrc[0]);
            Bool endOk = wideW ? (datIn == 4'hF) : (datIn[0] == 1);
            Bool ok = crcOk && endOk;
            if (ok) begin
              if (dIsIo) begin
                Bit#(4096) aligned = dRx << (4096 - actBits);
                nFnRegs[0] = aligned[4095:4088];
                nFnRegs[1] = aligned[4087:4080];
                nFnRegs[2] = aligned[4079:4072];
                nFnRegs[3] = aligned[4071:4064];
              end else begin
                store <= dRx << (4096 - actBits);
              end
              nBlkCnt = blkCntR + 1;
            end
            nDTok   = ok ? 4'b0101 : 4'b1011;
            dBusyN <= ok ? 10 : 0;
            nDNext  = 2;
            nDWait  = 2;
          end
          dRxCnt <= dRxCnt + 1;
        end
      end
      busyLeft <= nBusyLeft;
      blkCntR  <= nBlkCnt;
      dPh      <= nDPh;
      dNext    <= nDNext;
      dSh      <= nDSh;
      dTok     <= nDTok;
      dWait    <= nDWait;
      dRxArm   <= nDRxArm;
      dRxOn    <= nDRxOn;
      datOr    <= nDatOr;
      datOeR   <= nDatOeR;
      for (Integer k = 0; k < 16; k = k + 1) fnRegs[k] <= nFnRegs[k];
    end
  endrule

  interface SdCardPins pins;
    method Bit#(1) cmdO  = cmdOr;
    method Bit#(1) cmdOe = cmdOeR;
    method Bit#(4) datO  = datOr;
    method Bit#(1) datOe = datOeR;
    method Action card_in(Bit#(1) clk, Bit#(1) cmd, Bit#(4) dat);
      ckIn  <= clk;
      cmdIn <= cmd;
      datIn <= dat;
    endmethod
  endinterface

  method Action ctrl(Bool en, Bool sdioEn, Bool irqAssert, Bit#(32) ocr, Bit#(32) fn0Cis, Bit#(12) blkBytes, Bool wide4);
    enW   <= en;
    sdioW <= sdioEn;
    irqW  <= irqAssert;
    ocrW  <= ocr;
    cisW  <= fn0Cis;
    blkW  <= blkBytes;
    wideW <= wide4;
  endmethod

  method Bit#(6) lastCmd   = lastCmdR;
  method Bit#(8) cmdCnt    = cmdCntR;
  method Bit#(1) ioIrqSent = ioIrqR;
  method Bit#(8) blkCnt    = blkCntR;
  method Bool    selected  = selR;
endmodule

endpackage
