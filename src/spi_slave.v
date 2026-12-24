// spi_slave: byte-level SPI slave, mode 0 (CPOL=0, CPHA=0), MSB first.
// SCK/CS_n/MOSI are asynchronous pins: they are synchronized into `clk`
// and edges are detected in the `clk` domain.
// Requirement: SCK <= clk/8 (1.25 MHz at a 10 MHz system clock).
`default_nettype none
module spi_slave (
  input  wire       clk,
  input  wire       rst_n,
  input  wire       sck,
  input  wire       cs_n,
  input  wire       mosi,
  output wire       miso,
  input  wire [7:0] tx_byte,     // byte to send next; sampled at each byte boundary
  output reg  [7:0] rx_byte,
  output reg        rx_valid,    // 1-cycle pulse per received byte
  output wire       cs_start,    // 1-cycle pulse when CS_n falls
  output wire       cs_active
);
  wire sck_s, cs_s, mosi_s;
  pio_sync #(.W(3)) u_sync (.clk(clk), .rst_n(rst_n),
                            .d({sck, cs_n, mosi}), .q({sck_s, cs_s, mosi_s}));
  reg sck_d, cs_d;
  always @(posedge clk) begin
    if (!rst_n) begin sck_d <= 1'b0; cs_d <= 1'b1; end
    else begin sck_d <= sck_s; cs_d <= cs_s; end
  end
  wire sck_rise = sck_s & ~sck_d;
  wire sck_fall = ~sck_s & sck_d;
  assign cs_start  = ~cs_s & cs_d;
  assign cs_active = ~cs_s;

  reg [2:0] bit_cnt;
  reg [6:0] rx_shift;
  reg [7:0] tx_shift;

  always @(posedge clk) begin
    rx_valid <= 1'b0;
    if (!rst_n) begin
      bit_cnt <= 3'd0; rx_shift <= 7'd0; rx_byte <= 8'd0; tx_shift <= 8'd0;
    end else if (cs_s) begin
      bit_cnt <= 3'd0;
      tx_shift <= 8'd0;
    end else begin
      if (sck_rise) begin
        rx_shift <= {rx_shift[5:0], mosi_s};
        bit_cnt  <= bit_cnt + 3'd1;
        if (bit_cnt == 3'd7) begin
          rx_byte  <= {rx_shift, mosi_s};
          rx_valid <= 1'b1;
        end
      end
      if (sck_fall) begin
        if (bit_cnt == 3'd0) tx_shift <= tx_byte;    // byte boundary: load next
        else                 tx_shift <= {tx_shift[6:0], 1'b0};
      end
    end
  end
  assign miso = tx_shift[7];
endmodule
