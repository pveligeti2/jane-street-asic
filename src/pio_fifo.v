// pio_fifo: small synchronous FIFO, first-word-fall-through.
//  - rdata is valid whenever !empty
//  - push when full is ignored, pop when empty is ignored
//  - push and pop in the same cycle are both performed
`default_nettype none
module pio_fifo #(
  parameter WIDTH = 32,
  parameter DEPTH = 4,      // must be a power of two
  parameter AW    = 2       // log2(DEPTH)
) (
  input  wire             clk,
  input  wire             rst_n,
  input  wire             clear,
  input  wire             push,
  input  wire [WIDTH-1:0] wdata,
  input  wire             pop,
  output wire [WIDTH-1:0] rdata,
  output wire             empty,
  output wire             full,
  output wire [AW:0]      level
);
  reg [WIDTH-1:0] mem [0:DEPTH-1];
  reg [AW-1:0]    rd_ptr, wr_ptr;
  reg [AW:0]      count;

  wire do_push = push && !full;
  wire do_pop  = pop  && !empty;

  always @(posedge clk) begin
    if (!rst_n || clear) begin
      rd_ptr <= {AW{1'b0}};
      wr_ptr <= {AW{1'b0}};
      count  <= {(AW+1){1'b0}};
    end else begin
      if (do_push) wr_ptr <= wr_ptr + 1'b1;
      if (do_pop)  rd_ptr <= rd_ptr + 1'b1;
      if (do_push && !do_pop) count <= count + 1'b1;
      else if (do_pop && !do_push) count <= count - 1'b1;
    end
  end

  // storage has no reset (saves area); contents are only visible when !empty
  always @(posedge clk) begin
    if (do_push) mem[wr_ptr] <= wdata;
  end

  assign rdata = mem[rd_ptr];
  assign empty = (count == 0);
  assign full  = (count == DEPTH);
  assign level = count;
endmodule
