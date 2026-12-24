// pio_clkdiv: 1-cycle tick every `div` clocks (clock enable, not a clock)
// Author: Praneeth Veligeti
// Decisions:
//  - integer divider (UART 115200 @ 10 MHz -> div=11, 1.4% error, acceptable)
//  - div = 0 behaves like div = 1 (tick every clock)
//  - en low resets the count; counting restarts from 0 when en returns
`default_nettype none
module pio_clkdiv (
  input  wire        clk,
  input  wire        rst_n,
  input  wire        en,
  input  wire [15:0] div,
  output wire        tick
);

  reg [15:0] counter_q;   // current count (flip-flop output)
  reg [15:0] counter_d;   // next count (combinational)

  // last cycle of the period: count runs 0 .. div-1
  wire last = (counter_q + 16'd1 >= div);

  // next-state logic
  always @(*) begin
    if (!en)
      counter_d = 16'd0;
    else if (last)
      counter_d = 16'd0;
    else
      counter_d = counter_q + 16'd1;
  end

  // flip-flop
  always @(posedge clk) begin
    if (!rst_n)
      counter_q <= 16'd0;
    else
      counter_q <= counter_d;
  end

  assign tick = en && last;

endmodule
