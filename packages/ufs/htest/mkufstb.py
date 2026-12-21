"""ufs behavior testbench: verifies HCE, UIC LINKSTARTUP/GET/SET, UPIU PIO, and optional UTRD DMA."""
import json
import pathlib
import sys

out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
out.mkdir(parents=True, exist_ok=True)
cfg = json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}
label = cfg.get("label", "")
k = cfg.get("knobs") or {}
words = int(k.get("words", 64))
dma_en = bool(k.get("dma", False))
dev_en = bool(k.get("device", False))

txt = f'''package Ufs{label}Tb;

import ConfigReg::*;
import RegFile::*;
import RegIf::*;
import Ufs::*;

function Bit#(32) applyStrb(Bit#(32) oldD, Bit#(32) newD, Bit#(4) strb);
  Bit#(32) res = oldD;
  if (strb[0] == 1) res[7:0]   = newD[7:0];
  if (strb[1] == 1) res[15:8]  = newD[15:8];
  if (strb[2] == 1) res[23:16] = newD[23:16];
  if (strb[3] == 1) res[31:24] = newD[31:24];
  return res;
endfunction

(* synthesize *)
module mkUfs{label}Tb(Empty);
  UfsIfc#(8, 32, {words}) dut <- mkUfs(UfsCfg {{ dma: {str(dma_en).title()}, device: {str(dev_en).title()} }});
  RegFile#(Bit#(8), Bit#(32)) ram <- mkRegFileFull();
  Reg#(Bit#(16)) cyc <- mkConfigReg(0);
  Reg#(Bool) bad <- mkReg(False);

  rule tick;
    cyc <= cyc + 1;
    if (cyc > 2000) begin $display("TIMEOUT"); $finish(1); end
  endrule

  rule dma_ram;
    let req = dut.dma.req;
    Bit#(8) idx = truncate(req.addr >> 2);
    Bit#(32) old = ram.sub(idx);
    Bool doInit = (cyc >= 1 && cyc <= 5);
    Bit#(8) ia = idx;
    Bit#(32) iv = applyStrb(old, req.wdata, req.wstrb);
    case (cyc)
      1: begin ia = 8'h00; iv = 32'h0000_002A; end
      2: begin ia = 8'h01; iv = 32'd4; end
      3: begin ia = 8'h02; iv = 32'h0000_0080; end
      4: begin ia = 8'h03; iv = 32'h0; end
      5: begin ia = 8'h20; iv = 32'h1357_2468; end
    endcase
    if (doInit || (dut.dma.valid && req.write)) ram.upd(ia, iv);
    dut.dma.ready(!doInit && dut.dma.valid);
    dut.dma.resp(!doInit && dut.dma.valid, RegRsp {{ rdata: old, err: False }});
  endrule

  rule step (cyc >= 8 && cyc[1:0] == 0);
    Bool failNow = False;
    case (cyc >> 2)
      2: begin
        let x <- dut.regs.access(RegReq {{ addr: 8'hF4, write: False, wdata: 0, wstrb: 4'hF }});
        if (x.rdata != 32'h0600_004C) begin $display("FAIL arch_id=%08h", x.rdata); failNow = True; end
      end
      3: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h34, write: True, wdata: 32'h1, wstrb: 4'hF }});
      end
      4: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h24, write: True, wdata: 32'h0401, wstrb: 4'hF }});
      end
      5: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h90, write: True, wdata: 32'h16, wstrb: 4'hF }});
      end
      7: begin
        let x <- dut.regs.access(RegReq {{ addr: 8'h30, write: False, wdata: 0, wstrb: 4'hF }});
        if (x.rdata[3:0] != 4'hF || !dut.irq) begin $display("FAIL HCS=%08h irq=%0d", x.rdata, dut.irq); failNow = True; end
      end
      8: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h28, write: True, wdata: 32'h0400, wstrb: 4'hF }});
      end
      9: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h98, write: True, wdata: 32'h0012_3456, wstrb: 4'hF }});
      end
      10: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h90, write: True, wdata: 32'h02, wstrb: 4'hF }});
      end
      12: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h90, write: True, wdata: 32'h01, wstrb: 4'hF }});
      end
      14: begin
        let x <- dut.regs.access(RegReq {{ addr: 8'h9C, write: False, wdata: 0, wstrb: 4'hF }});
        if (x.rdata != 32'h0012_3456) begin $display("FAIL DME_GET=%08h", x.rdata); failNow = True; end
      end
      15: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h28, write: True, wdata: 32'h0401, wstrb: 4'hF }});
      end
      16: begin
        if ({str(dma_en).title()}) begin
          let _ <- dut.regs.access(RegReq {{ addr: 8'h50, write: True, wdata: 32'h0000_0000, wstrb: 4'hF }});
        end else begin
          let _ <- dut.regs.access(RegReq {{ addr: 8'hA0, write: True, wdata: 32'h2A, wstrb: 4'hF }});
        end
      end
      17: begin
        if ({str(dma_en).title()}) begin
          let _ <- dut.regs.access(RegReq {{ addr: 8'h60, write: True, wdata: 32'h1, wstrb: 4'hF }});
        end else begin
          let _ <- dut.regs.access(RegReq {{ addr: 8'hA4, write: True, wdata: 32'd4, wstrb: 4'hF }});
        end
      end
      18: begin
        if ({str(dma_en).title()}) begin
          let _ <- dut.regs.access(RegReq {{ addr: 8'h58, write: True, wdata: 32'h1, wstrb: 4'hF }});
        end else begin
          let _ <- dut.regs.access(RegReq {{ addr: 8'hA8, write: True, wdata: 32'h1357_2468, wstrb: 4'hF }});
        end
      end
      19: begin
        if (!{str(dma_en).title()}) begin
          let _ <- dut.regs.access(RegReq {{ addr: 8'h58, write: True, wdata: 32'h1, wstrb: 4'hF }});
        end
      end
      29: begin
        if ({str(dma_en).title()}) begin
          let d <- dut.regs.access(RegReq {{ addr: 8'hB4, write: False, wdata: 0, wstrb: 4'hF }});
          Bit#(32) ocs = ram.sub(8'h03);
          if (d.rdata != 1 || ocs != 32'h8000_0000 || !dut.irq) begin
            $display("FAIL dma cnt=%0d ocs=%08h irq=%0d", d.rdata, ocs, dut.irq);
            failNow = True;
          end
        end
      end
      30: begin
        if ({str(dma_en).title()}) begin
          let _ <- dut.regs.access(RegReq {{ addr: 8'h60, write: True, wdata: 32'h0, wstrb: 4'hF }});
        end
      end
      31: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h28, write: True, wdata: 32'hFFFF, wstrb: 4'hF }});
      end
      32: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'hA0, write: True, wdata: 32'h28, wstrb: 4'hF }});
      end
      33: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'hA4, write: True, wdata: 32'd4, wstrb: 4'hF }});
      end
      34: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h58, write: True, wdata: 32'h1, wstrb: 4'hF }});
      end
      37: begin
        let x <- dut.regs.access(RegReq {{ addr: 8'hAC, write: False, wdata: 0, wstrb: 4'hF }});
        if (x.rdata != 32'h1357_2468) begin $display("FAIL read10=%08h", x.rdata); failNow = True; end
        if ({str(dev_en).title()}) begin
          let du <- dut.regs.access(RegReq {{ addr: 8'hB8, write: False, wdata: 0, wstrb: 4'hF }});
          if (du.rdata[7:0] != 8'h31 && du.rdata[7:0] != 8'h21) begin
            $display("FAIL dev_upiu=%08h", du.rdata); failNow = True;
          end
        end
        if (bad || failNow) $finish(1);
        $display("PASS ufs");
        $finish(0);
      end
    endcase
    if (failNow) bad <= True;
  endrule
endmodule
endpackage
'''
(out / f"Ufs{label}Tb.bsv").write_text(txt, encoding="utf-8")
