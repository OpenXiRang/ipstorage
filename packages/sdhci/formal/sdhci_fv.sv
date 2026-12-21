module sdhci_fv (
  input wire clk,
  input wire rst,
  input wire adma_start,
  input wire desc_valid,
  input wire desc_end,
  input wire [1:0] desc_act,
  input wire dma_rsp_valid
);
  localparam [1:0] ST_IDLE = 2'd0, ST_FETCH = 2'd1, ST_XFER = 2'd2, ST_ERR = 2'd3;
  reg [1:0] st = ST_IDLE;
  reg adma_err = 1'b0;
  reg dma_active = 1'b0;

  always @(posedge clk) begin
    if (rst) begin
      st <= ST_IDLE;
      adma_err <= 1'b0;
      dma_active <= 1'b0;
    end else begin
      adma_err <= 1'b0;
      case (st)
        ST_IDLE: if (adma_start) begin
          st <= ST_FETCH;
          dma_active <= 1'b1;
        end
        ST_FETCH: if (dma_rsp_valid) begin
          if (!desc_valid) begin
            st <= ST_ERR;
            adma_err <= 1'b1;
            dma_active <= 1'b0;
          end else if (desc_act == 2'b10) begin
            st <= ST_XFER;
          end else if (desc_end) begin
            st <= ST_IDLE;
            dma_active <= 1'b0;
          end
        end
        ST_XFER: if (dma_rsp_valid) begin
          if (desc_end) begin
            st <= ST_IDLE;
            dma_active <= 1'b0;
          end else begin
            st <= ST_FETCH;
          end
        end
        ST_ERR: st <= ST_IDLE;
      endcase
    end
  end

  reg past_valid = 1'b0;
  always @(posedge clk) begin
    past_valid <= 1'b1;
    if (!past_valid) assume(rst);
    if (past_valid && !rst) begin
      // Invalid ADMA2 descriptor must never enter transfer state and must raise error.
      if (!$past(rst) && $past(st == ST_FETCH && dma_rsp_valid && !desc_valid)) begin
        assert(adma_err);
        assert(st == ST_ERR);
        assert(!dma_active);
      end
      // Idle/Err state must never keep DMA active.
      if (st == ST_IDLE || st == ST_ERR)
        assert(!dma_active);
    end
  end
endmodule
