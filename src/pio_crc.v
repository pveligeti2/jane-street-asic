// pio_crc: ProtoEmu extension — combinational CRC step.
//
// Absorbs up to 32 serial bits per call into a CRC register of programmable
// width (1..16) and polynomial. Bits are consumed in time order: bits[0]
// first, bits[nbits-1] last. Standard MSB-first (non-reflected) LFSR:
//
//   for each bit b:  fb  = b ^ crc[width-1]
//                    crc = (crc << 1) & mask
//                    if (fb) crc ^= poly
//
// `poly` omits the implicit x^width term (e.g. CRC-16/USB: 16'h8005,
// CRC5-USB: 5'h05, CRC-15-CAN: 15'h4599). Feeding bits in wire order gives
// the CRC as defined by those protocols; init value / final inversion /
// bit-reversal are done in firmware with MOV (invert, bit-reverse ops).
`default_nettype none
module pio_crc (
  input  wire [15:0] crc_in,
  input  wire [31:0] bits,
  input  wire [5:0]  nbits,     // 0..32
  input  wire [4:0]  width_m1,  // CRC width minus 1 (0..15)
  input  wire [15:0] poly,
  output reg  [15:0] crc_out
);
  wire [15:0] mask = 16'hFFFF >> (5'd15 - width_m1[3:0]);
  integer i;
  reg fb;
  always @(*) begin
    fb      = 1'b0;
    crc_out = crc_in & mask;
    for (i = 0; i < 32; i = i + 1) begin
      if (i < nbits) begin
        fb      = bits[i] ^ crc_out[width_m1[3:0]];
        crc_out = (crc_out << 1) & mask;
        if (fb) crc_out = crc_out ^ (poly & mask);
      end
    end
  end
  wire _unused = width_m1[4];
endmodule
