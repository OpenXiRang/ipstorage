"""iDMA behavioral testbench: 1D descriptor byte move and 2D multi-rep strided move."""
import json
import pathlib
import sys

out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
out.mkdir(parents=True, exist_ok=True)
cfg = json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}
label = cfg.get("label", "")
k = cfg.get("knobs") or {}
fd = int(k.get("fifoDepth", 8))
nd = bool(k.get("nd2d", True))

(out / f"Idma{label}Tb.bsv").write_text(f'''package Idma{label}Tb;

import ConfigReg::*;
import RegIf::*;
import Idma::*;

(* synthesize *)
module mkIdma{label}Tb(Empty);
  IdmaIfc#(8, 32, {fd}) dut <- mkIdma(IdmaCfg {{ nd2d: {str(nd).title()} }});
  Reg#(Bit#(8)) step <- mkConfigReg(0);
  Reg#(Bool) bad <- mkConfigReg(False);
  Reg#(Bool) irqObs <- mkConfigReg(False);
  Reg#(Bit#(16)) wdCyc <- mkConfigReg(0);

  rule watchdog;
    wdCyc <= wdCyc + 1;
    if (wdCyc > 500) begin $display("FAIL TIMEOUT IdmaTb"); $finish(1); end
  endrule

  rule obs_irq;
    irqObs <= dut.irq;
  endrule

  rule run;
    Bool failNow = False;
    case (step)
      0: noAction;
      1: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h00, write: True, wdata: 32'h3, wstrb: 4'hF }});
      end
      2: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h04, write: True, wdata: 32'h8000_0000, wstrb: 4'hF }});
      end
      3: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h08, write: True, wdata: 32'h8001_0000, wstrb: 4'hF }});
      end
      4: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h0C, write: True, wdata: 32'd64, wstrb: 4'hF }});
      end
      5: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h10, write: True, wdata: 32'h03_40_0040, wstrb: 4'hF }}); // 3 reps
      end
      6: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h14, write: True, wdata: {("32'h2" if nd else "32'h1")}, wstrb: 4'hF }});
      end
      12: begin
        let mv <- dut.regs.access(RegReq {{ addr: 8'h18, write: False, wdata: 0, wstrb: 4'hF }});
        let st <- dut.regs.access(RegReq {{ addr: 8'h1C, write: False, wdata: 0, wstrb: 4'hF }});
        Bit#(32) expBytes = ({str(nd).title()}) ? 32'd192 : 32'd64;
        if (!irqObs || mv.rdata != expBytes || st.rdata[0] != 1'b1) begin
          $display("FAIL idma mv=%0d exp=%0d st=%08h irq=%b", mv.rdata, expBytes, st.rdata, irqObs); failNow = True;
        end
      end
      default: if (step >= 14) begin
        if (bad || failNow) $finish(1);
        else begin $display("PASS IdmaTb"); $finish(0); end
      end
    endcase
    if (failNow) bad <= True;
    step <= step + 1;
  endrule
endmodule

endpackage
''', encoding="utf-8", newline="\n")
