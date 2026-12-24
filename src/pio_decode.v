// pio_decode: purely combinational decoder for RP2040-PIO-compatible
// 16-bit instructions, plus the ProtoEmu CRC extension in reserved MOV slots.
//
//   [15:13] opcode | [12:8] delay / side-set | [7:0] operand
//
// Reserved / unimplemented encodings decode as NOP (is_nop = 1), so they
// always have defined behaviour (deviation from RP2040, which leaves them
// undefined).
`default_nettype none
module pio_decode (
  input  wire [15:0] instr,
  // side-set configuration (from config registers)
  input  wire [2:0]  side_count,   // side-set bits incl. enable bit (0..5)
  input  wire        side_en,      // 1: MSB of side-set field is an enable

  // which instruction
  output wire        is_jmp,
  output wire        is_wait,
  output wire        is_in,
  output wire        is_out,
  output wire        is_push,
  output wire        is_pull,
  output wire        is_mov,
  output wire        is_irq,
  output wire        is_set,
  output wire        is_nop,

  // delay / side-set
  output wire [4:0]  delay,
  output wire        side_valid,   // drive side-set pins this instruction
  output wire [4:0]  side_data,    // side-set value, LSB-aligned

  // operand sub-fields
  output wire [2:0]  f_hi,         // [7:5]: JMP cond / IN src / OUT dst / MOV dst / SET dst
  output wire [4:0]  f_lo,         // [4:0]: JMP addr / bit count / SET data / IRQ index
  output wire        wait_pol,     // WAIT [7]
  output wire [1:0]  wait_src,     // WAIT [6:5]
  output wire        pp_if,        // PUSH IfFull / PULL IfEmpty [6]
  output wire        pp_block,     // PUSH/PULL Block [5]
  output wire [1:0]  mov_op,       // MOV [4:3]
  output wire [2:0]  mov_src,      // MOV [2:0]
  output wire        irq_clr,      // IRQ [6]
  output wire        irq_wait      // IRQ [5]
);
  localparam OP_JMP  = 3'b000;
  localparam OP_WAIT = 3'b001;
  localparam OP_IN   = 3'b010;
  localparam OP_OUT  = 3'b011;
  localparam OP_PP   = 3'b100;
  localparam OP_MOV  = 3'b101;
  localparam OP_IRQ  = 3'b110;
  localparam OP_SET  = 3'b111;

  wire [2:0] opcode  = instr[15:13];
  wire [4:0] dly_ss  = instr[12:8];
  wire [7:0] operand = instr[7:0];

  assign f_hi     = operand[7:5];
  assign f_lo     = operand[4:0];
  assign wait_pol = operand[7];
  assign wait_src = operand[6:5];
  assign pp_if    = operand[6];
  assign pp_block = operand[5];
  assign mov_op   = operand[4:3];
  assign mov_src  = operand[2:0];
  assign irq_clr  = operand[6];
  assign irq_wait = operand[5];

  // ---- reserved-encoding checks (decode to NOP) ----
  wire wait_ok = (operand[6:5] != 2'b11);                           // WAIT src 11 reserved
  wire in_ok   = (operand[7:6] != 2'b10);                           // IN src 100/101 reserved
  wire pp_ok   = (operand[4:0] == 5'd0);                            // PUSH/PULL [4:0] must be 0
  wire irq_ok  = (operand[7] == 1'b0);                              // IRQ [7] must be 0
  wire set_ok  = (operand[7:5] == 3'b000) || (operand[7:5] == 3'b001) ||
                 (operand[7:5] == 3'b010) || (operand[7:5] == 3'b100);
  // MOV: op 11 reserved. Dest 011 and src 100 are the CRC extension (valid).
  wire mov_ok  = (operand[4:3] != 2'b11);

  assign is_jmp  = (opcode == OP_JMP);
  assign is_wait = (opcode == OP_WAIT) && wait_ok;
  assign is_in   = (opcode == OP_IN)   && in_ok;
  assign is_out  = (opcode == OP_OUT);
  assign is_push = (opcode == OP_PP)   && !operand[7] && pp_ok;
  assign is_pull = (opcode == OP_PP)   &&  operand[7] && pp_ok;
  assign is_mov  = (opcode == OP_MOV)  && mov_ok;
  assign is_irq  = (opcode == OP_IRQ)  && irq_ok;
  assign is_set  = (opcode == OP_SET)  && set_ok;
  assign is_nop  = !(is_jmp | is_wait | is_in | is_out | is_push |
                     is_pull | is_mov | is_irq | is_set);

  // ---- delay / side-set split ----
  // The top `side_count` bits of [12:8] are side-set (incl. enable bit if
  // side_en); the remaining low bits are delay.
  wire [2:0] sc = (side_count > 3'd5) ? 3'd5 : side_count;
  wire [4:0] ss_field  = dly_ss >> (3'd5 - sc);              // side-set bits, LSB-aligned
  wire [4:0] dly_mask  = (5'b11111 >> sc);
  assign delay = dly_ss & dly_mask;

  wire [2:0] data_bits = (side_en && sc != 3'd0) ? (sc - 3'd1) : sc;
  wire [4:0] data_mask = ~(5'b11111 << data_bits);
  wire       en_bit    = ss_field[data_bits];                 // enable = MSB of side field
  assign side_data  = ss_field & data_mask;
  assign side_valid = (sc != 3'd0) && (side_en ? en_bit : 1'b1) && (data_bits != 3'd0);

`ifndef SYNTHESIS
  // simulation-only: instruction name for waveform viewing (display as ASCII)
  reg [8*4-1:0] instr_name;
  always @(*) begin
    case (1'b1)
      is_jmp:  instr_name = "JMP ";
      is_wait: instr_name = "WAIT";
      is_in:   instr_name = "IN  ";
      is_out:  instr_name = "OUT ";
      is_push: instr_name = "PUSH";
      is_pull: instr_name = "PULL";
      is_mov:  instr_name = "MOV ";
      is_irq:  instr_name = "IRQ ";
      is_set:  instr_name = "SET ";
      default: instr_name = "NOP ";
    endcase
  end
`endif
endmodule
