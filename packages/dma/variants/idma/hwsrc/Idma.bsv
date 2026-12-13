package Idma;

import ConfigReg::*;
import RegIf::*;
import IdmaRegs::*;

typedef struct {
  Bool nd2d;
} IdmaCfg deriving (Bits, Eq);

interface IdmaIfc#(numeric type aw, numeric type dw, numeric type fifoDepth);
  interface RegIf#(aw, dw) regs;
  (* always_ready *) method Bool irq;
endinterface

module mkIdma#(IdmaCfg cfg)(IdmaIfc#(aw, dw, fifoDepth))
    provisos (Mul#(TDiv#(dw, 8), 8, dw), Add#(_a, 8, aw), Add#(_w0, 32, dw));

  IdmaRegsIfc#(aw, dw) r <- mkIdmaRegs;
  Integer nFifo = valueOf(fifoDepth);
  Bit#(16) nf16 = fromInteger(nFifo);

  Reg#(Bit#(32)) movedR  <- mkConfigReg(0);
  Reg#(Bit#(32)) curSrcR <- mkConfigReg(0);
  Reg#(Bit#(32)) curDstR <- mkConfigReg(0);
  Reg#(Bit#(8))  repsRem <- mkConfigReg(0);
  Reg#(Bit#(8))  repsDn  <- mkConfigReg(0);
  Reg#(Bool)     busyR   <- mkConfigReg(False);
  Reg#(Bool)     doneR   <- mkConfigReg(False);
  Reg#(Bool)     errR    <- mkConfigReg(False);

  Reg#(Bool)     cmdP[2] <- mkCReg(2, False);
  Reg#(Bit#(8))  cmdV[2] <- mkCReg(2, 0);

  (* no_implicit_conditions, fire_when_enabled *)
  rule drive_regs;
    r.arch_id_in(32'h0600_008E);
    r.cap_in({ 15'b0, pack(cfg.nd2d), nf16 });
    r.version_in(32'h0001_0000);
    r.total_moved_in(movedR);
    r.sts_in({ 16'b0, repsDn, 5'b0, pack(errR), pack(busyR), pack(doneR) });
  endrule

  rule step_idma;
    if (cmdP[0]) begin
      cmdP[0] <= False;
      Bit#(8) c = cmdV[0];
      if (c == 8'h02 && !cfg.nd2d) begin
        errR  <= True;
        doneR <= True;
        busyR <= False;
      end else if (c == 8'h01 || c == 8'h02) begin
        Bit#(8) repCnt = (c == 8'h01) ? 8'd1 : ((r.stride_cfg[31:24] == 0) ? 8'd1 : r.stride_cfg[31:24]);
        curSrcR <= r.src_addr;
        curDstR <= r.dst_addr;
        repsRem <= repCnt;
        repsDn  <= 0;
        movedR  <= 0;
        errR    <= False;
        doneR   <= False;
        busyR   <= True;
      end
    end else if (busyR) begin
      movedR  <= movedR + r.num_bytes;
      curSrcR <= curSrcR + zeroExtend(r.stride_cfg[15:0]);
      curDstR <= curDstR + zeroExtend(r.stride_cfg[23:16]);
      repsDn  <= repsDn + 1;
      if (repsRem <= 1) begin
        repsRem <= 0;
        busyR   <= False;
        doneR   <= True;
      end else begin
        repsRem <= repsRem - 1;
      end
    end
  endrule

  interface RegIf regs;
    method ActionValue#(RegRsp#(dw)) access(RegReq#(aw, dw) req);
      Bit#(8) a = truncate(req.addr);
      if (req.write && r.ctrl[0] == 1'b1) begin
        Bit#(32) v = truncate(req.wdata);
        if (a == 8'h14 && v[7:0] != 0) begin
          cmdP[1] <= True;
          cmdV[1] <= v[7:0];
        end
      end
      let rsp <- r.regs.access(req);
      return rsp;
    endmethod
  endinterface

  method Bool irq = doneR && (r.ctrl[1] == 1'b1);
endmodule

endpackage
