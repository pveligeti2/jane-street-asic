// pio_imem: 32 x 16-bit instruction memory in flip-flops.
// One write port (host), one combinational read port (state machine).
`default_nettype none
module pio_imem (
  input  wire        clk,
  input  wire        we,
  input  wire [4:0]  waddr,
  input  wire [15:0] wdata,
  input  wire [4:0]  raddr,
  output wire [15:0] rdata
);
  reg [15:0] mem [0:31];
  always @(posedge clk) begin
    if (we) mem[waddr] <= wdata;
  end
  assign rdata = mem[raddr];
endmodule
