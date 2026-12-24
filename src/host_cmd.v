// host_cmd: decodes the SPI command stream, holds the configuration
// registers, and moves data between the host and the state machine.
//
// One command per CS_n low period. Command byte first, then payload:
//   0x10 a h l       : imem[a[4:0]] <= {h,l}
//   0x2r h l         : config register r (0..7) <= {h,l}
//   0x30 b3 b2 b1 b0 : push 32-bit word into TX FIFO
//   0x40 c           : control: c[0] = enable SM, c[1] = restart (pulse),
//                      c[2] = clear FIFOs (pulse)
//   0x50 h l         : execute instruction {h,l} immediately (host EXEC)
//   0x60 x x x x     : pop RX FIFO; word returned MSB first on MISO
//                      (0 if empty)
//   0x70 x x         : read status (byte 1) and IRQ flags (byte 2)
//   0x80 m           : clear IRQ flags (write 1 to clear)
//   0x90 x x x       : read debug: {pc}, crc[15:8], crc[7:0]
`default_nettype none
module host_cmd (
  input  wire        clk,
  input  wire        rst_n,
  // from / to spi_slave
  input  wire [7:0]  rx_byte,
  input  wire        rx_valid,
  input  wire        cs_start,
  output reg  [7:0]  tx_byte,
  // instruction memory write
  output reg         imem_we,
  output reg  [4:0]  imem_waddr,
  output reg  [15:0] imem_wdata,
  // TX FIFO push
  output reg         txf_push,
  output reg  [31:0] txf_wdata,
  input  wire        txf_full,
  // RX FIFO pop
  output reg         rxf_pop,
  input  wire [31:0] rxf_rdata,
  input  wire        rxf_empty,
  // control
  output reg         sm_en,
  output reg         sm_restart,
  output reg         fifo_clear,
  output reg         hexec_req,
  output reg  [15:0] hexec_instr,
  output reg  [7:0]  irq_clear,
  // status in
  input  wire [7:0]  status,
  input  wire [7:0]  irq_flags,
  input  wire [4:0]  pc,
  input  wire [15:0] crc,
  // configuration registers
  output reg  [15:0] cfg0, cfg1, cfg2, cfg3, cfg4, cfg5, cfg6, cfg7
);
  reg [7:0]  cmd;
  reg [2:0]  idx;        // payload byte index (0 = command byte)
  reg [31:0] buf_q;      // collected payload
  reg [31:0] rd_word;    // word being returned on MISO

  wire [31:0] buf_next = {buf_q[23:0], rx_byte};

  always @(posedge clk) begin
    imem_we <= 1'b0; txf_push <= 1'b0; rxf_pop <= 1'b0;
    sm_restart <= 1'b0; fifo_clear <= 1'b0; hexec_req <= 1'b0; irq_clear <= 8'd0;
    if (!rst_n) begin
      cmd <= 8'd0; idx <= 3'd0; buf_q <= 32'd0; rd_word <= 32'd0; tx_byte <= 8'd0;
      imem_waddr <= 5'd0; imem_wdata <= 16'd0; txf_wdata <= 32'd0;
      sm_en <= 1'b0; hexec_instr <= 16'd0;
      cfg0 <= 16'd1;         // CLKDIV = 1
      cfg1 <= 16'h1F00;      // wrap_top = 31, wrap_bottom = 0
      cfg2 <= 16'd0;
      cfg3 <= 16'h000C;      // OUT and IN shift right, thresholds 32
      cfg4 <= 16'd0;
      cfg5 <= 16'd0;
      cfg6 <= 16'd0;
      cfg7 <= 16'd0;
    end else begin
      if (cs_start) begin
        idx <= 3'd0; tx_byte <= 8'd0;
      end
      if (rx_valid) begin
        if (idx == 3'd0) begin
          cmd <= rx_byte;
          idx <= 3'd1;
          buf_q <= 32'd0;
          // prepare the first response byte for read commands
          case (rx_byte[7:4])
            4'h6: begin
              rd_word <= rxf_empty ? 32'd0 : rxf_rdata;
              tx_byte <= rxf_empty ? 8'd0  : rxf_rdata[31:24];
              rxf_pop <= !rxf_empty;
            end
            4'h7: tx_byte <= status;
            4'h9: tx_byte <= {3'd0, pc};
            default: tx_byte <= 8'd0;
          endcase
        end else begin
          buf_q <= buf_next;
          if (idx != 3'd7) idx <= idx + 3'd1;
          // next response byte
          case (cmd[7:4])
            4'h6: case (idx)
                    3'd1: tx_byte <= rd_word[23:16];
                    3'd2: tx_byte <= rd_word[15:8];
                    3'd3: tx_byte <= rd_word[7:0];
                    default: tx_byte <= 8'd0;
                  endcase
            4'h7: tx_byte <= (idx == 3'd1) ? irq_flags : 8'd0;
            4'h9: case (idx)
                    3'd1: tx_byte <= crc[15:8];
                    3'd2: tx_byte <= crc[7:0];
                    default: tx_byte <= 8'd0;
                  endcase
            default: tx_byte <= 8'd0;
          endcase
          // commands complete on their last payload byte
          case (cmd[7:4])
            4'h1: if (idx == 3'd3) begin
                    imem_we <= 1'b1; imem_waddr <= buf_q[12:8]; imem_wdata <= buf_next[15:0];
                  end
            4'h2: if (idx == 3'd2) begin
                    case (cmd[2:0])
                      3'd0: cfg0 <= buf_next[15:0];
                      3'd1: cfg1 <= buf_next[15:0];
                      3'd2: cfg2 <= buf_next[15:0];
                      3'd3: cfg3 <= buf_next[15:0];
                      3'd4: cfg4 <= buf_next[15:0];
                      3'd5: cfg5 <= buf_next[15:0];
                      3'd6: cfg6 <= buf_next[15:0];
                      default: cfg7 <= buf_next[15:0];
                    endcase
                  end
            4'h3: if (idx == 3'd4) begin
                    txf_push <= !txf_full; txf_wdata <= buf_next;
                  end
            4'h4: if (idx == 3'd1) begin
                    sm_en <= rx_byte[0]; sm_restart <= rx_byte[1]; fifo_clear <= rx_byte[2];
                  end
            4'h5: if (idx == 3'd2) begin
                    hexec_req <= 1'b1; hexec_instr <= buf_next[15:0];
                  end
            4'h8: if (idx == 3'd1) irq_clear <= rx_byte;
            default: ;
          endcase
        end
      end
    end
  end
  wire _unused = &{1'b0, cmd[3], buf_q[31:24], rd_word[31:24]};
endmodule
