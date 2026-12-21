package Ufs;

import Vector::*;
import ConfigReg::*;
import RegIf::*;
import UfsRegs::*;

typedef struct {
  Bool dma;
  Bool device;
} UfsCfg;

interface UfsIfc#(numeric type aw, numeric type dw, numeric type words);
  interface RegIf#(aw, dw)      regs;
  interface RegManager#(32, 32) dma;
  (* always_ready *) method Bool irq;
endinterface

typedef enum { UfsIdle, UfsRdOp, UfsRdLba, UfsRdBuf, UfsXferData, UfsWrOcs } UfsDmaSt deriving (Bits, Eq);

module mkUfs#(UfsCfg cfg)(UfsIfc#(aw, dw, words))
    provisos (Mul#(TDiv#(dw, 8), 8, dw), Add#(_a, 8, aw),
              Add#(_w0, 1, dw), Add#(_w1, 32, dw),
              Add#(_idx, TLog#(words), 32));

  UfsRegsIfc#(aw, dw) r <- mkUfsRegs(UfsRegsCfg { dma: cfg.dma, device: cfg.device });

  Integer nWords = valueOf(words);
  Vector#(words, Reg#(Bit#(32))) mem <- replicateM(mkConfigReg(0));

  Reg#(Bool)     linkUpR   <- mkConfigReg(False);
  Reg#(Bit#(32)) isR[2]    <- mkCReg(2, 0);
  Reg#(Bit#(32)) uicAttrR  <- mkConfigReg(32'h0001_0003);
  Reg#(Bit#(32)) uicResR   <- mkConfigReg(0);
  Reg#(Bit#(32)) upiuRdatR <- mkConfigReg(0);
  Reg#(Bit#(32)) upiuRespR <- mkConfigReg(0);
  Reg#(Bit#(32)) dmaCntR   <- mkConfigReg(0);

  Reg#(Bool)     uicPend[2] <- mkCReg(2, False);
  Reg#(Bit#(32)) uicOp[2]   <- mkCReg(2, 0);
  Reg#(Bool)     dbPend[2]  <- mkCReg(2, False);
  Reg#(Bit#(32)) dbVal[2]   <- mkCReg(2, 0);

  Wire#(Bool)            dmaRdy  <- mkDWire(False);
  Wire#(Bool)            dmaRspV <- mkDWire(False);
  Wire#(RegRsp#(32))     dmaRspX <- mkDWire(unpack(0));
  Reg#(UfsDmaSt)         dmaSt   <- mkConfigReg(UfsIdle);
  Reg#(Bool)             dmaBusy <- mkConfigReg(False);
  Reg#(Bool)             dmaSent <- mkConfigReg(False);
  Reg#(RegReq#(32, 32))  dmaReq  <- mkConfigReg(unpack(0));
  Reg#(Bit#(8))          dOp     <- mkConfigReg(0);
  Reg#(Bit#(32))         dLba    <- mkConfigReg(0);
  Reg#(Bit#(32))         dBuf    <- mkConfigReg(0);
  Reg#(Bit#(8))          dOcs    <- mkConfigReg(0);

  (* no_implicit_conditions, fire_when_enabled *)
  rule drive_regs;
    Bit#(16) nw = fromInteger(nWords);
    Bool en = (r.hce_en == 1'b1);
    Bit#(32) hcsV = { 28'b0, pack(en), pack(en && linkUpR), pack(en && linkUpR), pack(en && linkUpR) };
    r.arch_id_in(32'h0600_004C);
    r.cap_in({ 14'b0, pack(cfg.device), pack(cfg.dma), nw });
    r.version_in(32'h0001_0000);
    r.hba_cap_in(32'h018F_001F);
    r.ver_in(32'h0000_0310);
    r.is_in(isR[0]);
    r.hcs_in(hcsV);
    r.uicarg3_in(uicResR);
    r.upiu_rdata_in(upiuRdatR);
    r.upiu_resp_in(upiuRespR);
    r.dma_done_in(cfg.dma ? dmaCntR : 0);
    r.dev_upiu_in(cfg.device ? { 8'b0, upiuRespR[15:8], dOp, (dOp == 8'h2A ? 8'h31 : 8'h21) } : 0);
  endrule

  rule step_core;
    Bit#(32) setIs = 0;
    if (r.hce_en == 1'b0) begin
      linkUpR <= False;
      if (dmaSt != UfsIdle && !dmaBusy) dmaSt <= UfsIdle;
    end else begin
      if (uicPend[0]) begin
        uicPend[0] <= False;
        Bit#(8) ucmd = uicOp[0][7:0];
        if (ucmd == 8'h16) begin
          linkUpR <= True;
          uicResR <= 32'h0000_0000;
          setIs = setIs | 32'h0400; // UCCS
        end else if (ucmd == 8'h01) begin
          uicResR <= { 8'h00, (r.uicarg1[0] == 1'b1 ? uicAttrR[23:0] : uicAttrR[23:0]) };
          setIs = setIs | 32'h0400;
        end else if (ucmd == 8'h02) begin
          uicAttrR <= r.uicarg2 ^ (r.uicarg1 & 0);
          uicResR  <= 32'h0000_0000;
          setIs = setIs | 32'h0400;
        end else begin
          uicResR <= 32'h0100_0000;
        end
      end else if (dbPend[0] && dbVal[0][0] == 1'b1) begin
        dbPend[0] <= False;
        if (cfg.dma && r.utrlrsr_run == 1'b1 && linkUpR && dmaSt == UfsIdle) begin
          dmaReq  <= RegReq { addr: r.utrlba, write: False, wdata: 0, wstrb: 4'hF };
          dmaBusy <= True;
          dmaSent <= False;
          dmaSt   <= UfsRdOp;
        end else if (linkUpR) begin
          Bit#(8) op = r.upiu_op[7:0];
          Bit#(8) ocs = 8'h00;
          Bit#(8) scsiSts = 8'h00;
          Bit#(TLog#(words)) idx = truncate(r.upiu_lba);
          Bool ok = (r.upiu_lba < fromInteger(nWords));
          case (op)
            8'h00: noAction;
            8'h12: upiuRdatR <= 32'h5546_5333; // "UFS3"
            8'h2A: if (ok) mem[idx] <= r.upiu_wdata; else scsiSts = 8'h02;
            8'h28: if (ok) upiuRdatR <= mem[idx];    else scsiSts = 8'h02;
            default: begin ocs = 8'h01; scsiSts = 8'h02; end
          endcase
          upiuRespR <= { 1'b1, 15'b0, ocs, scsiSts };
          setIs = setIs | 32'h0001; // UTRCS
        end
      end else if (cfg.dma && !dmaBusy) begin
        case (dmaSt)
          UfsRdLba: begin
            dmaReq  <= RegReq { addr: r.utrlba + 4, write: False, wdata: 0, wstrb: 4'hF };
            dmaBusy <= True;
            dmaSent <= False;
          end
          UfsRdBuf: begin
            dmaReq  <= RegReq { addr: r.utrlba + 8, write: False, wdata: 0, wstrb: 4'hF };
            dmaBusy <= True;
            dmaSent <= False;
          end
          UfsXferData: begin
            if (dOp == 8'h2A) begin
              dmaReq  <= RegReq { addr: dBuf, write: False, wdata: 0, wstrb: 4'hF };
              dmaBusy <= True;
              dmaSent <= False;
            end else if (dOp == 8'h28 || dOp == 8'h12) begin
              Bit#(TLog#(words)) idx = truncate(dLba);
              Bool ok = (dOp == 8'h12) || (dLba < fromInteger(nWords));
              Bit#(32) wv = (dOp == 8'h12) ? 32'h5546_5333 : (ok ? mem[idx] : 0);
              dmaReq  <= RegReq { addr: dBuf, write: True, wdata: wv, wstrb: 4'hF };
              dmaBusy <= True;
              dmaSent <= False;
              dOcs    <= ok ? 8'h00 : 8'h02;
            end else begin
              dOcs  <= 8'h01;
              dmaSt <= UfsWrOcs;
            end
          end
          UfsWrOcs: begin
            dmaReq  <= RegReq { addr: r.utrlba + 12, write: True, wdata: { 1'b1, 23'b0, dOcs }, wstrb: 4'hF };
            dmaBusy <= True;
            dmaSent <= False;
          end
          default: noAction;
        endcase
      end else if (cfg.dma && dmaBusy && dmaRspV) begin
        dmaBusy <= False;
        dmaSent <= False;
        case (dmaSt)
          UfsRdOp:  begin dOp <= dmaRspX.rdata[7:0]; dmaSt <= UfsRdLba; end
          UfsRdLba: begin dLba <= dmaRspX.rdata; dmaSt <= UfsRdBuf; end
          UfsRdBuf: begin dBuf <= dmaRspX.rdata; dmaSt <= UfsXferData; end
          UfsXferData: begin
            if (dOp == 8'h2A) begin
              Bit#(TLog#(words)) idx = truncate(dLba);
              if (dLba < fromInteger(nWords)) begin mem[idx] <= dmaRspX.rdata; dOcs <= 8'h00; end
              else dOcs <= 8'h02;
            end
            dmaSt <= UfsWrOcs;
          end
          UfsWrOcs: begin
            dmaCntR   <= dmaCntR + 1;
            upiuRespR <= { 1'b1, 15'b0, dOcs, 8'h00 };
            setIs     = setIs | 32'h0001;
            dmaSt     <= UfsIdle;
          end
          default: dmaSt <= UfsIdle;
        endcase
      end
    end

    if (setIs != 0) isR[0] <= isR[0] | setIs;
  endrule

  rule dma_ack (cfg.dma && dmaBusy && !dmaSent && dmaRdy && !dmaRspV);
    dmaSent <= True;
  endrule

  rule catch_sw;
    if (r.is_clr_wr) isR[1] <= isR[1] & ~r.is_clr_wr_val;
    if (r.uiccmd_wr) begin uicPend[1] <= True; uicOp[1] <= r.uiccmd_wr_val; end
    Bool nxDbPend = dbPend[1];
    if (r.utrldbr_wr) begin nxDbPend = True; dbVal[1] <= r.utrldbr_wr_val; end
    if (r.utrlclr_wr && r.utrlclr_wr_val[0] == 1'b1) nxDbPend = False;
    dbPend[1] <= nxDbPend;
  endrule

  interface regs = r.regs;
  interface RegManager dma;
    method Bool valid = cfg.dma && dmaBusy && !dmaSent;
    method RegReq#(32, 32) req = dmaReq;
    method Action ready(Bool v); dmaRdy._write(v); endmethod
    method Action resp(Bool v, RegRsp#(32) x);
      dmaRspV._write(v);
      dmaRspX._write(x);
    endmethod
  endinterface
  method Bool irq = ((isR[0] & r.ie) != 0);
endmodule

endpackage
