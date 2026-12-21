package Sdhci;

export Sdhci::*, SdCard::*;

// SD/SDIO 主机控制器（兼可选 SD/SDIO 卡端 Target 与 ADMA2 Scatter-Gather DMA）。
// 保持默认 single-block PIO 512B 行为与原版逐拍一致；按特性旋钮开放变长块（1..512B）、
// 多块传输（CMD18/CMD25 + Auto-CMD12）、SDIO 3.0（CMD5/52/53 + DAT[1] 异步中断）、
// ADMA2 32 位描述符 DMA 与独立可综合 SdCardTarget。

import Vector::*;
import RegIf::*;
import SdhciRegs::*;
import SdFrame::*;
import SdCard::*;

typedef struct {
  Bool   bus4;
  Bool   irqInject;
  Bool   sdio;
  Bool   adma2;
  String role;
} SdhciCfg;

interface SdPins;
  (* always_ready, result = "clk" *)    method Bit#(1) clk;
  (* always_ready, result = "cmd_o" *)  method Bit#(1) cmdO;
  (* always_ready, result = "cmd_oe" *) method Bit#(1) cmdOe;
  (* always_ready, result = "dat_o" *)  method Bit#(4) datO;
  (* always_ready, result = "dat_oe" *) method Bit#(1) datOe;
  (* always_ready, always_enabled, prefix = "" *)
  method Action lines((* port = "cmd_i" *) Bit#(1) cmd, (* port = "dat_i" *) Bit#(4) dat);
endinterface

interface SdhciIfc#(numeric type aw, numeric type dw);
  interface RegIf#(aw, dw)      regs;
  interface SdPins              sd;
  interface RegManager#(32, 32) dma;
  interface SdCardPins          card;
  (* always_ready *) method Bool irq;
endinterface

typedef enum { EIdle, ESend, EWait, ERecv, EBusy, ETail } Eng deriving (Bits, Eq);
typedef enum { DNone, DFill, DGap, DSend, DTok, DBusy, DWait, DRecv, DDrain } Dat deriving (Bits, Eq);
typedef enum { AdIdle, AdFetchAttr, AdFetchAddr, AdXferRd, AdXferWr, AdDone } AdmaSt deriving (Bits, Eq);

module mkSdhci#(SdhciCfg cfg)(SdhciIfc#(aw, dw))
    provisos (Mul#(TDiv#(dw, 8), 8, dw), Add#(_a, 8, aw), Add#(_w0, 1, dw), Add#(_w1, 12, dw),
              Add#(_w2, 16, dw), Add#(_w3, 2, dw), Add#(_w4, 3, dw), Add#(_w5, 32, dw),
              Add#(_w6, 4, dw), Add#(_w7, 6, dw), Add#(_w8, 8, dw));

  SdhciRegsIfc#(aw, dw) r <- mkSdhciRegs(SdhciRegsCfg {
    irqInject: cfg.irqInject,
    adma2: cfg.adma2
  });

  Bool cardRoleEn = (cfg.role != "host");
  Bool cardOnly   = (cfg.role == "card");
  Bit#(2) roleBits = cardOnly ? 2'd1 : ((cfg.role == "dual") ? 2'd2 : 2'd0);

  SdCardTargetIfc cardTgt <- mkSdCardTarget;

  Reg#(Eng)       st     <- mkReg(EIdle);
  Reg#(Resp)      rt     <- mkReg(tagged RespNone);
  Reg#(Bit#(48))  txSh   <- mkReg(0);
  Reg#(UInt#(8))  txLeft <- mkReg(0);
  Reg#(Bit#(136)) rxSh   <- mkReg(0);
  Reg#(UInt#(8))  rxCnt  <- mkReg(0);
  Reg#(UInt#(16)) tmo    <- mkReg(0);
  Reg#(Bit#(120)) resp   <- mkReg(0);
  Reg#(Bit#(1))   sdclk  <- mkReg(0);
  Reg#(Bit#(1))   ckPrev <- mkReg(0);
  Reg#(Bit#(8))   divCnt <- mkReg(0);
  Reg#(Bit#(1))   cmdOr  <- mkReg(1);
  Reg#(Bit#(1))   cmdOeR <- mkReg(0);
  Reg#(Bit#(14))  evs    <- mkReg(0);

  Reg#(Dat)                  ds     <- mkReg(DNone);
  Reg#(Bit#(4096))           blk    <- mkReg(0);
  Reg#(UInt#(8))             words  <- mkReg(0);
  Reg#(UInt#(13))            dn     <- mkReg(0);
  Reg#(UInt#(16))            blkRem <- mkReg(1);
  Reg#(Bool)                 auto12Pend <- mkReg(False);
  Vector#(4, Reg#(Bit#(16))) c16    <- replicateM(mkReg(0));
  Vector#(4, Reg#(Bit#(16))) crcRx  <- replicateM(mkReg(0));
  Reg#(UInt#(16))            dtmo   <- mkReg(0);
  Reg#(Bit#(4))              tok    <- mkReg(0);
  Reg#(Bit#(4))              datOr  <- mkReg(4'hF);
  Reg#(Bit#(1))              datOeR <- mkReg(0);
  Reg#(Bit#(32))             irqInj[2] <- mkCReg(2, 0);

  // ADMA2 32-bit Scatter-Gather DMA engine state
  Reg#(AdmaSt)          adSt      <- mkReg(AdIdle);
  Reg#(Bit#(32))        adPtr     <- mkReg(0);
  Reg#(Bit#(32))        adAttrLen <- mkReg(0);
  Reg#(Bit#(32))        adBufAddr <- mkReg(0);
  Reg#(UInt#(16))       adWordsRem <- mkReg(0);
  Reg#(Bool)            adDescEnd <- mkReg(False);
  Reg#(Bool)            adDescInt <- mkReg(False);
  Reg#(Bool)            adIsRead  <- mkReg(False);
  Reg#(Bit#(32))        adErrR    <- mkReg(0);
  Reg#(Bool)            dmaBusy   <- mkReg(False);
  Reg#(Bool)            dmaSent <- mkReg(False);
  Reg#(RegReq#(32, 32)) dmaReqR   <- mkReg(unpack(0));
  Wire#(Bool)           dmaRdy    <- mkDWire(False);
  Wire#(Bool)           dmaRspV   <- mkDWire(False);
  Wire#(RegRsp#(32))    dmaRspX   <- mkDWire(unpack(0));
  Reg#(Bool)            admaDoneW <- mkReg(False);
  Reg#(Bool)            admaErrW  <- mkReg(False);

  Reg#(Bool)     go[2]   <- mkCReg(2, False);
  Reg#(Bool)     rst[2]  <- mkCReg(2, False);
  Reg#(Bool)     rstD[2] <- mkCReg(2, False);
  Reg#(Bool)     rdP[2]  <- mkCReg(2, False);
  Reg#(Bool)     wrP[2]  <- mkCReg(2, False);
  Reg#(Bit#(32)) wrV[2]  <- mkCReg(2, 0);

  Wire#(Bit#(1)) cmdIn <- mkDWire(1);
  Wire#(Bit#(4)) datIn <- mkDWire(4'hF);

  Bit#(1) anyErr = r.ints_cto | r.ints_ccrc | r.ints_cend | r.ints_cidx
                 | r.ints_dto | r.ints_dcrc | r.ints_dend | r.ints_adma;
  Bit#(32) isr = {6'b0, r.ints_adma, 2'b0, r.ints_dend, r.ints_dcrc, r.ints_dto,
                  r.ints_cidx, r.ints_cend, r.ints_ccrc, r.ints_cto,
                  anyErr, 6'b0, r.ints_cint, 2'b0, r.ints_rdready, r.ints_wrready,
                  r.ints_dma, 1'b0, r.ints_xfer, r.ints_cmddone};

  Bool admaActive = cfg.adma2 && (r.cmd_dmaen == 1) && (r.hctl_dma_sel == 2'd2);
  UInt#(13) effBytes = (r.blk_size == 0 || r.blk_size > 512) ? 512 : zeroExtend(unpack(r.blk_size));
  UInt#(8)  effWords = truncate((effBytes + 3) >> 2);
  UInt#(13) effBits  = effBytes << 3;
  UInt#(13) effNibs  = effBytes << 1;

  function Bit#(1) b(Bool x) = x ? 1 : 0;
  function Bit#(32) swap(Bit#(32) x) = {x[7:0], x[15:8], x[23:16], x[31:24]};

  rule drive_card_ctrl;
    Bool enC = cardRoleEn && (r.card_ctrl_en == 1) && (cardOnly || r.card_ctrl_dual_card == 1);
    cardTgt.ctrl(enC, cfg.sdio && (r.card_ctrl_sdio_en == 1),
                 r.card_ctrl_irq_assert == 1, r.card_ocr, r.card_fn0_cis,
                 r.blk_size, cfg.bus4 && (r.hctl_bus4 == 1));
  endrule

  rule mark;
    if (r.cmd_index_wr) go[1] <= True;
    if ((r.clk_rstall_wr && r.clk_rstall_wr_val == 1) || (r.clk_rstcmd_wr && r.clk_rstcmd_wr_val == 1))
      rst[1] <= True;
    if ((r.clk_rstall_wr && r.clk_rstall_wr_val == 1) || (r.clk_rstdat_wr && r.clk_rstdat_wr_val == 1))
      rstD[1] <= True;
    if (r.pio_rd) rdP[1] <= True;
    if (r.pio_wr) begin
      wrP[1] <= True;
      wrV[1] <= r.pio_wr_val;
    end
    if (cfg.irqInject && r.irq_set_wr) irqInj[1] <= r.irq_set_wr_val;
  endrule

  rule show;
    r.resp0_in(resp[31:0]);
    r.resp1_in(resp[63:32]);
    r.resp2_in(resp[95:64]);
    r.resp3_in(zeroExtend(resp[119:96]));
    r.pio_in(swap(rdP[0] ? blk[4063:4032] : blk[4095:4064]));
    r.state_cmdinh_in((st != EIdle || go[0]) ? 1 : 0);
    r.state_datinh_in(ds != DNone ? 1 : 0);
    r.state_dowrite_in((ds == DFill || ds == DGap || ds == DSend || ds == DTok || ds == DBusy) ? 1 : 0);
    r.state_doread_in((ds == DWait || ds == DRecv || ds == DDrain) ? 1 : 0);
    r.state_wrready_in((ds == DFill && !admaActive) ? 1 : 0);
    r.state_rdready_in((ds == DDrain && !admaActive) ? 1 : 0);
    r.state_present_in(1);
    r.state_stable_in(1);
    r.state_dat0_in(datIn[0]);
    r.state_cmdlvl_in(cmdIn);
    r.clk_stable_in(r.clk_inten);

    Bit#(32) en = r.inten;
    Bit#(32) inj = cfg.irqInject ? irqInj[0] : 0;
    Bit#(14) ev = evs | {inj[25], inj[8], inj[3], inj[22:20], inj[5], inj[4], inj[1], inj[19:16], inj[0]};
    if (ev[0] == 1 && en[0] == 1)   r.ints_cmddone_set(1);
    if (ev[1] == 1 && en[16] == 1)  r.ints_cto_set(1);
    if (ev[2] == 1 && en[17] == 1)  r.ints_ccrc_set(1);
    if (ev[3] == 1 && en[18] == 1)  r.ints_cend_set(1);
    if (ev[4] == 1 && en[19] == 1)  r.ints_cidx_set(1);
    if (ev[5] == 1 && en[1] == 1)   r.ints_xfer_set(1);
    if (ev[6] == 1 && en[4] == 1)   r.ints_wrready_set(1);
    if (ev[7] == 1 && en[5] == 1)   r.ints_rdready_set(1);
    if (ev[8] == 1 && en[20] == 1)  r.ints_dto_set(1);
    if (ev[9] == 1 && en[21] == 1)  r.ints_dcrc_set(1);
    if (ev[10] == 1 && en[22] == 1) r.ints_dend_set(1);
    if (ev[11] == 1 && en[3] == 1)  r.ints_dma_set(1);
    if (ev[12] == 1 && en[8] == 1)  r.ints_cint_set(1);
    if (ev[13] == 1 && en[25] == 1) r.ints_adma_set(1);
    Bool errNow = (ev[1] == 1 && en[16] == 1) || (ev[2] == 1 && en[17] == 1)
               || (ev[3] == 1 && en[18] == 1) || (ev[4] == 1 && en[19] == 1)
               || (ev[8] == 1 && en[20] == 1) || (ev[9] == 1 && en[21] == 1)
               || (ev[10] == 1 && en[22] == 1) || (ev[13] == 1 && en[25] == 1);
    r.ints_err_in((anyErr == 1 || errNow) ? 1 : 0);
    r.caps_in(32'h0100_0000 | (cfg.adma2 ? 32'h0008_0000 : 0));
    r.adma_err_in(cfg.adma2 ? adErrR : 0);
    r.card_stat_last_cmd_in(cardRoleEn ? cardTgt.lastCmd : 0);
    r.card_stat_cmd_cnt_in(cardRoleEn ? cardTgt.cmdCnt : 0);
    r.card_stat_io_irq_sent_in(cardRoleEn ? cardTgt.ioIrqSent : 0);
    r.card_stat_blk_cnt_in(cardRoleEn ? cardTgt.blkCnt : 0);
    r.card_stat_selected_in(cardRoleEn && cardTgt.selected ? 1 : 0);
    r.arch_id_in(32'h0600_0025);
    r.cap_in({26'b0, roleBits, pack(cfg.adma2), pack(cfg.sdio), pack(cfg.irqInject), pack(cfg.bus4)});
    r.ver_in(32'h0002_0000);
  endrule

  rule step;
    Eng       s   = st;
    Resp      t   = rt;
    Bit#(48)  ts  = txSh;
    UInt#(8)  tl  = txLeft;
    Bit#(136) rs  = rxSh;
    UInt#(8)  rc  = rxCnt;
    UInt#(16) to  = tmo;
    Bit#(120) rp  = resp;
    Bit#(1)   co  = cmdOr;
    Bit#(1)   coe = cmdOeR;
    Bit#(1)   ck  = sdclk;
    Bit#(8)   dc  = divCnt;
    Bool done = False;
    Bool eTo  = False;
    Bool eCrc = False;
    Bool eIdx = False;
    Bool eEnd = False;

    Dat        dsl  = ds;
    Bit#(4096) bk   = blk;
    UInt#(8)   wn   = words;
    UInt#(13)  nn   = dn;
    UInt#(16)  brem = blkRem;
    Bool       a12  = auto12Pend;
    Vector#(4, Bit#(16)) cr16 = newVector;
    Vector#(4, Bit#(16)) crx  = newVector;
    for (Integer k = 0; k < 4; k = k + 1) begin
      cr16[k] = c16[k];
      crx[k]  = crcRx[k];
    end
    UInt#(16)  dt   = dtmo;
    Bit#(4)    tk   = tok;
    Bit#(4)    dout = datOr;
    Bit#(1)    doe  = datOeR;
    Bool wide  = cfg.bus4 && (r.hctl_bus4 == 1);
    Bool xfer  = False;
    Bool evWr  = False;
    Bool evRd  = False;
    Bool eDto  = False;
    Bool eDcrc = False;
    Bool eDend = False;
    Bool eDma  = admaDoneW;
    Bool eCint = cfg.sdio && !wide && (dsl == DNone) && (datIn[1] == 0) && (r.inten[8] == 1);
    Bool eAdma = admaErrW;
    AdmaSt   nAdSt      = adSt;
    Bit#(32) nAdPtr     = adPtr;
    Bit#(32) nAdErrR    = adErrR;
    Bool     nAdmaDoneW = False;
    Bool     nAdmaErrW  = False;
    Bool     clrDmaSent = False;
    Bool     setDmaSent = False;

    if (r.clk_carden == 1 && !(cardRoleEn && (cardOnly || r.card_ctrl_dual_card == 1))) begin
      if (dc >= r.clk_div) begin
        dc = 0;
        ck = ~ck;
      end else
        dc = dc + 1;
    end
    Bool rise = sdclk == 1 && ckPrev == 0;
    Bool fall = sdclk == 0 && ckPrev == 1;

    if (rst[0]) begin
      s   = EIdle;
      coe = 0;
      co  = 1;
      tl  = 0;
      rc  = 0;
      to  = 0;
      a12 = False;
    end else if (go[0] && s == EIdle) begin
      t  = respOf(r.cmd_resp, r.cmd_crc == 1, r.cmd_idx == 1);
      ts = cmdFrame(r.cmd_index, r.arg);
      tl = 48;
      s  = ESend;
    end else if (a12 && s == EIdle) begin
      a12 = False;
      t   = respOf(2'd3, True, True);
      ts  = cmdFrame(6'd12, 32'h0);
      tl  = 48;
      s   = ESend;
    end else
      case (s)
        ESend:
          if (fall) begin
            if (tl > 0) begin
              coe = 1;
              co  = ts[47];
              ts  = ts << 1;
              tl  = tl - 1;
            end else begin
              coe = 0;
              co  = 1;
              to  = 0;
              rc  = 0;
              s   = t == tagged RespNone ? ETail : EWait;
            end
          end
        EWait:
          if (rise) begin
            if (cmdIn == 0) begin
              rs = 0;
              rc = 1;
              s  = ERecv;
            end else if (to >= 64) begin
              eTo = True;
              s   = EIdle;
            end else
              to = to + 1;
          end
        ERecv:
          if (rise) begin
            rs = {rs[134:0], cmdIn};
            rc = rc + 1;
            if (rc == respLen(t)) begin
              if (t == tagged R136) begin
                rp = parse136(rs);
                if (rs[0] == 0) eEnd = True;
                else done = True;
                s = EIdle;
              end else begin
                Resp48 p = parse48(r.cmd_index, rs[47:0]);
                eCrc = checksCrc(t) && !p.crcOk;
                eIdx = checksIndex(t) && !p.indexOk;
                eEnd = !p.endOk;
                rp   = zeroExtend(p.body);
                if (eCrc || eIdx || eEnd)
                  s = EIdle;
                else if (waitsBusy(t))
                  s = EBusy;
                else begin
                  done = True;
                  s    = EIdle;
                end
              end
            end
          end
        EBusy:
          if (rise && datIn[0] == 1) begin
            done = True;
            s    = EIdle;
          end
        ETail:
          if (rise) begin
            if (to >= 7) begin
              done = True;
              s    = EIdle;
            end else
              to = to + 1;
          end
      endcase

    // Data path (supports 1..512 bytes, multi-block CMD18/CMD25 + Auto-CMD12, PIO & ADMA2)
    if (rstD[0]) begin
      dsl   = DNone;
      doe   = 0;
      dout  = 4'hF;
      nAdSt  = AdIdle;
      dmaBusy <= False;
      clrDmaSent = True;
    end else begin
      if (done && r.cmd_data == 1 && dsl == DNone) begin
        wn = 0;
        nn = 0;
        dt = 0;
        brem = (r.cmd_multiblk == 1 && r.cmd_cnten == 1 && r.blk_count > 1)
                 ? unpack(r.blk_count) : 1;
        if (r.cmd_read == 1)
          dsl = DWait;
        else begin
          dsl = DFill;
          if (admaActive) begin
            nAdPtr     = r.adma_addr;
            adIsRead  <= False;
            nAdSt      = AdFetchAttr;
            nAdErrR    = 0;
          end else begin
            evWr = True;
          end
        end
      end

      // ADMA2 descriptor & word streaming FSM
      if (cfg.adma2) begin
        if (adSt != AdIdle && !dmaBusy) begin
          case (adSt)
            AdFetchAttr: begin
              dmaReqR <= RegReq { addr: adPtr, write: False, wdata: 0, wstrb: 4'hF };
              dmaBusy <= True;
              clrDmaSent = True;
            end
            AdFetchAddr: begin
              dmaReqR <= RegReq { addr: adPtr + 4, write: False, wdata: 0, wstrb: 4'hF };
              dmaBusy <= True;
              clrDmaSent = True;
            end
            AdXferRd: begin
              // Host write to SD card: fetch word from system memory -> push into blk
              if (adWordsRem == 0 || wn >= effWords) begin
                if (adDescInt) nAdmaDoneW = True;
                if (adDescEnd || wn >= effWords) begin
                  nAdSt = AdDone;
                  if (wn >= effWords) begin
                    bk = (effBits < 4096) ? (bk << (4096 - effBits)) : bk;
                    nn = 0;
                    dsl = DGap;
                  end
                end else begin
                  nAdPtr = adPtr + 8;
                  nAdSt  = AdFetchAttr;
                end
              end else begin
                dmaReqR <= RegReq { addr: adBufAddr, write: False, wdata: 0, wstrb: 4'hF };
                dmaBusy <= True;
                clrDmaSent = True;
              end
            end
            AdXferWr: begin
              // Host read from SD card: pop word from blk -> write to system memory
              if (adWordsRem == 0 || wn >= effWords) begin
                if (adDescInt) nAdmaDoneW = True;
                if (adDescEnd || wn >= effWords) begin
                  nAdSt = AdDone;
                  if (wn >= effWords) begin
                    if (brem > 1) begin
                      brem = brem - 1;
                      wn = 0;
                      nn = 0;
                      dt = 0;
                      dsl = DWait;
                    end else begin
                      xfer = True;
                      dsl  = DNone;
                      if (r.cmd_acmd12 == 1) a12 = True;
                    end
                  end
                end else begin
                  nAdPtr = adPtr + 8;
                  nAdSt  = AdFetchAttr;
                end
              end else begin
                dmaReqR <= RegReq { addr: adBufAddr, write: True, wdata: swap(bk[4095:4064]), wstrb: 4'hF };
                dmaBusy <= True;
                clrDmaSent = True;
              end
            end
            AdDone: nAdSt = AdIdle;
            default: nAdSt = AdIdle;
          endcase
        end else if (adSt != AdIdle && dmaBusy && !dmaSent && dmaRdy && !dmaRspV) begin
          setDmaSent = True;
        end else if (adSt != AdIdle && dmaBusy && dmaRspV) begin
          dmaBusy <= False;
          clrDmaSent = True;
          case (adSt)
            AdFetchAttr: begin
              Bit#(32) al = dmaRspX.rdata;
              adAttrLen <= al;
              Bool dValid = (al[0] == 1);
              Bool dEnd   = (al[1] == 1);
              Bool dInt   = (al[2] == 1);
              Bit#(2) act = al[5:4];
              if (!dValid) begin
                nAdErrR   = 32'h0000_0001;
                nAdmaErrW = True;
                nAdSt     = AdIdle;
                dsl      = DNone;
              end else if (act == 2'b00) begin
                if (dInt) nAdmaDoneW = True;
                if (dEnd) nAdSt = AdDone;
                else begin nAdPtr = adPtr + 8; nAdSt = AdFetchAttr; end
              end else begin
                adDescEnd <= dEnd;
                adDescInt <= dInt;
                nAdSt      = AdFetchAddr;
              end
            end
            AdFetchAddr: begin
              Bit#(32) da = dmaRspX.rdata;
              Bit#(2) act = adAttrLen[5:4];
              if (act == 2'b11) begin
                nAdPtr = da;
                nAdSt  = AdFetchAttr;
              end else begin
                Bit#(16) blen = adAttrLen[31:16];
                UInt#(16) wcnt = (blen == 0) ? 16'd128 : ((zeroExtend(unpack(blen)) + 3) >> 2);
                adBufAddr  <= da;
                adWordsRem <= wcnt;
                nAdSt       = adIsRead ? AdXferWr : AdXferRd;
              end
            end
            AdXferRd: begin
              bk = (bk << 32) | zeroExtend(swap(dmaRspX.rdata));
              wn = wn + 1;
              adBufAddr  <= adBufAddr + 4;
              adWordsRem <= adWordsRem - 1;
              if (wn >= effWords) begin
                bk = (effBits < 4096) ? (bk << (4096 - effBits)) : bk;
                nn = 0;
                dsl = DGap;
                if (adDescInt) eDma = True;
                nAdSt = AdIdle;
              end
            end
            AdXferWr: begin
              bk = bk << 32;
              wn = wn + 1;
              adBufAddr  <= adBufAddr + 4;
              adWordsRem <= adWordsRem - 1;
              if (wn >= effWords) begin
                if (adDescInt) eDma = True;
                nAdSt = AdIdle;
                if (brem > 1) begin
                  brem = brem - 1;
                  wn = 0;
                  nn = 0;
                  dt = 0;
                  dsl = DWait;
                end else begin
                  xfer = True;
                  dsl  = DNone;
                  if (r.cmd_acmd12 == 1) a12 = True;
                end
              end
            end
            default: nAdSt = AdIdle;
          endcase
        end
      end

      case (dsl)
        DFill:
          if (!admaActive && wrP[0]) begin
            bk = (bk << 32) | zeroExtend(swap(wrV[0]));
            wn = wn + 1;
            if (wn == effWords) begin
              bk  = (effBits < 4096) ? (bk << (4096 - effBits)) : bk;
              nn  = 0;
              dsl = DGap;
            end
          end
        DGap:
          if (rise) begin
            if (nn >= 1) begin
              nn = 0;
              for (Integer k = 0; k < 4; k = k + 1) cr16[k] = 0;
              dsl = DSend;
            end else
              nn = nn + 1;
          end
        DSend:
          if (fall) begin
            UInt#(13) datN = wide ? effNibs : effBits;
            UInt#(13) crcN = datN + 16;
            UInt#(13) endN = crcN + 2;
            if (nn == endN) begin
              doe  = 0;
              dout = 4'hF;
              dt   = 0;
              tk   = 0;
              nn   = 0;
              dsl  = DTok;
            end else begin
              doe = 1;
              if (nn == 0)
                dout = wide ? 4'b0000 : 4'b1110;
              else if (nn <= datN) begin
                if (wide) begin
                  Bit#(4) nib = bk[4095:4092];
                  dout = nib;
                  for (Integer k = 0; k < 4; k = k + 1) cr16[k] = crc16Step(cr16[k], nib[k]);
                  bk = bk << 4;
                end else begin
                  dout = {3'b111, bk[4095]};
                  cr16[0] = crc16Step(cr16[0], bk[4095]);
                  bk = bk << 1;
                end
              end else if (nn <= crcN) begin
                if (wide) begin
                  dout = {cr16[3][15], cr16[2][15], cr16[1][15], cr16[0][15]};
                  for (Integer k = 0; k < 4; k = k + 1) cr16[k] = cr16[k] << 1;
                end else begin
                  dout = {3'b111, cr16[0][15]};
                  cr16[0] = cr16[0] << 1;
                end
              end else
                dout = 4'hF;
              nn = nn + 1;
            end
          end
        DTok:
          if (rise) begin
            if (nn == 0) begin
              if (datIn[0] == 0)
                nn = 1;
              else if (dt >= 64) begin
                eDto = True;
                dsl  = DNone;
              end else
                dt = dt + 1;
            end else begin
              tk = {tk[2:0], datIn[0]};
              nn = nn + 1;
              if (nn == 5) begin
                if (tokenOf(tk[3:1]) == Accepted)
                  dsl = DBusy;
                else begin
                  eDcrc = True;
                  dsl   = DNone;
                end
              end
            end
          end
        DBusy:
          if (rise && datIn[0] == 1) begin
            if (brem > 1) begin
              brem = brem - 1;
              wn   = 0;
              nn   = 0;
              dt   = 0;
              dsl  = DFill;
              if (admaActive) begin
                nAdPtr    = adPtr + 8;
                adIsRead <= False;
                nAdSt     = AdFetchAttr;
              end else begin
                evWr = True;
              end
            end else begin
              xfer = True;
              dsl  = DNone;
              if (r.cmd_acmd12 == 1) a12 = True;
            end
          end
        DWait:
          if (rise) begin
            if ((wide && datIn == 4'b0000) || (!wide && datIn[0] == 0)) begin
              nn = 1;
              for (Integer k = 0; k < 4; k = k + 1) cr16[k] = 0;
              dsl = DRecv;
            end else if (dt >= 1024) begin
              eDto = True;
              dsl  = DNone;
            end else
              dt = dt + 1;
          end
        DRecv:
          if (rise) begin
            UInt#(13) datN = wide ? effNibs : effBits;
            UInt#(13) crcN = datN + 16;
            if (nn <= datN) begin
              if (wide) begin
                bk = {bk[4091:0], datIn};
                for (Integer k = 0; k < 4; k = k + 1) cr16[k] = crc16Step(cr16[k], datIn[k]);
              end else begin
                bk = {bk[4094:0], datIn[0]};
                cr16[0] = crc16Step(cr16[0], datIn[0]);
              end
            end else if (nn <= crcN) begin
              if (wide) begin
                for (Integer k = 0; k < 4; k = k + 1) crx[k] = {crx[k][14:0], datIn[k]};
              end else
                crx[0] = {crx[0][14:0], datIn[0]};
            end else begin
              Bool crcBad = wide ? (crx[0] != cr16[0] || crx[1] != cr16[1] || crx[2] != cr16[2] || crx[3] != cr16[3])
                                 : (crx[0] != cr16[0]);
              Bool endBad = wide ? (datIn != 4'b1111) : (datIn[0] == 0);
              if (crcBad)
                eDcrc = True;
              else if (endBad)
                eDend = True;
              else begin
                bk = (effBits < 4096) ? (bk << (4096 - effBits)) : bk;
                wn = 0;
                if (admaActive) begin
                  nAdPtr    = r.adma_addr;
                  adIsRead <= True;
                  nAdSt     = AdFetchAttr;
                  nAdErrR   = 0;
                  dsl      = DDrain;
                end else begin
                  evRd = True;
                  dsl  = DDrain;
                end
              end
              if (crcBad || endBad) dsl = DNone;
            end
            nn = nn + 1;
          end
        DDrain:
          if (!admaActive && rdP[0]) begin
            bk = bk << 32;
            wn = wn + 1;
            if (wn == effWords) begin
              if (brem > 1) begin
                brem = brem - 1;
                wn   = 0;
                nn   = 0;
                dt   = 0;
                dsl  = DWait;
              end else begin
                xfer = True;
                dsl  = DNone;
                if (r.cmd_acmd12 == 1) a12 = True;
              end
            end
          end
      endcase
    end

    st     <= s;
    rt     <= t;
    txSh   <= ts;
    txLeft <= tl;
    rxSh   <= rs;
    rxCnt  <= rc;
    tmo    <= to;
    resp   <= rp;
    cmdOr  <= co;
    cmdOeR <= coe;
    sdclk  <= ck;
    ckPrev <= sdclk;
    divCnt <= dc;
    evs    <= {b(eAdma), b(eCint), b(eDma), b(eDend), b(eDcrc), b(eDto), b(evRd), b(evWr),
               b(xfer), b(eIdx), b(eEnd), b(eCrc), b(eTo), b(done)};
    ds     <= dsl;
    blk    <= bk;
    words  <= wn;
    dn     <= nn;
    blkRem <= brem;
    auto12Pend <= a12;
    for (Integer k = 0; k < 4; k = k + 1) begin
      c16[k]   <= cr16[k];
      crcRx[k] <= crx[k];
    end
    dtmo   <= dt;
    tok    <= tk;
    datOr  <= dout;
    datOeR <= doe;
    go[0]   <= False;
    rst[0]  <= False;
    rstD[0] <= False;
    rdP[0]  <= False;
    wrP[0]  <= False;
    irqInj[0] <= 0;
    adSt      <= nAdSt;
    adPtr     <= nAdPtr;
    adErrR    <= nAdErrR;
    admaDoneW <= nAdmaDoneW;
    admaErrW  <= nAdmaErrW;
    if (clrDmaSent) dmaSent <= False;
    else if (setDmaSent) dmaSent <= True;
  endrule

  interface regs = r.regs;

  interface SdPins sd;
    method Bit#(1) clk   = sdclk;
    method Bit#(1) cmdO  = cmdOr;
    method Bit#(1) cmdOe = cmdOeR;
    method Bit#(4) datO  = datOr;
    method Bit#(1) datOe = datOeR;
    method Action lines(Bit#(1) cmd, Bit#(4) dat);
      cmdIn <= cmd;
      datIn <= dat;
    endmethod
  endinterface

  interface RegManager dma;
    method Bool valid = cfg.adma2 && dmaBusy && !dmaSent;
    method RegReq#(32, 32) req = dmaReqR;
    method Action ready(Bool v); dmaRdy._write(v); endmethod
    method Action resp(Bool v, RegRsp#(32) x);
      dmaRspV._write(v);
      dmaRspX._write(x);
    endmethod
  endinterface

  interface card = cardTgt.pins;

  method Bool irq = (isr & r.sigen) != 0;
endmodule

endpackage
