// pio_sm: one RP2040-PIO-compatible state machine (+ ProtoEmu CRC extension).
//
// Single-cycle: one instruction is fetched, decoded and executed per `tick`.
// All architectural state updates only on an execution step.
//
// Per step:
//   1. If the delay counter is non-zero: decrement it, nothing else happens.
//   2. Otherwise pick the instruction (host EXEC > OUT/MOV EXEC > imem[pc]).
//   3. Drive side-set (even if the instruction then stalls).
//   4. If the instruction stalls: hold PC, keep the instruction pending.
//      Otherwise: execute, update PC (jump / wrap / +1), load delay.
//
// Deviations / simplifications vs RP2040 are listed in docs/microarch.md.
`default_nettype none
module pio_sm (
  input  wire        clk,
  input  wire        rst_n,
  input  wire        en,            // SM enabled
  input  wire        tick,          // clock-divider enable
  input  wire        restart,       // 1-cycle: reset internal state, PC <- 0

  // host-forced instruction (SMx_INSTR equivalent)
  input  wire        hexec_req,
  input  wire [15:0] hexec_instr,

  // instruction memory
  output wire [4:0]  pc,
  input  wire [15:0] imem_rdata,

  // configuration
  input  wire [4:0]  wrap_bottom,
  input  wire [4:0]  wrap_top,
  input  wire [3:0]  jmp_pin,
  input  wire        side_en,
  input  wire        side_pindir,
  input  wire [2:0]  status_n,
  input  wire        status_sel,     // 0: TX level < N, 1: RX level < N
  input  wire        autopull,
  input  wire        autopush,
  input  wire        out_shiftdir,   // 1 = right (LSB first)
  input  wire        in_shiftdir,    // 1 = right
  input  wire [4:0]  pull_thresh,    // 0 = 32
  input  wire [4:0]  push_thresh,    // 0 = 32
  input  wire [2:0]  out_base,
  input  wire [3:0]  out_count,      // 0..8
  input  wire [2:0]  set_base,
  input  wire [2:0]  set_count,      // 0..5
  input  wire [2:0]  side_base,
  input  wire [2:0]  side_count,     // 0..5, includes enable bit
  input  wire [3:0]  in_base,        // 0..15
  input  wire [15:0] crc_poly,
  input  wire [4:0]  crc_width_m1,
  input  wire [1:0]  crc_src,        // bit0: snoop OUT, bit1: snoop IN

  // TX FIFO (host -> SM)
  input  wire [31:0] tx_rdata,
  input  wire        tx_empty,
  input  wire [2:0]  tx_level,
  output reg         tx_pop,
  // RX FIFO (SM -> host)
  output reg         rx_push,
  output reg  [31:0] rx_wdata,
  input  wire        rx_full,
  input  wire [2:0]  rx_level,

  // pins
  input  wire [15:0] gpio_in,        // synchronized
  output wire [7:0]  pins_out,
  output wire [7:0]  pins_oe,

  // IRQ flags
  output wire [7:0]  irq_flags,
  input  wire [7:0]  irq_clear,      // host write-1-to-clear

  // debug / status
  output wire        stalled,
  output wire [15:0] crc_value,
  output wire        hexec_busy
);
  // ------------------------------------------------------------------
  // helpers
  // ------------------------------------------------------------------
  function [7:0] rotl8;
    input [7:0] v; input [2:0] b;
    begin rotl8 = (v << b) | (v >> (4'd8 - b)); end
  endfunction

  function [15:0] rotr16;
    input [15:0] v; input [3:0] b;
    begin rotr16 = (v >> b) | (v << (5'd16 - b)); end
  endfunction

  // write `count` bits of `data` to pins starting at `base` (wrapping mod 8)
  function [7:0] wr8;
    input [7:0] cur; input [2:0] base; input [3:0] count; input [7:0] data;
    reg [7:0] m;
    begin
      m    = (count >= 4'd8) ? 8'hFF : ~(8'hFF << count);
      wr8  = (cur & ~rotl8(m, base)) | rotl8(data & m, base);
    end
  endfunction

  function [31:0] rev32;
    input [31:0] v; integer k;
    begin for (k = 0; k < 32; k = k + 1) rev32[k] = v[31-k]; end
  endfunction

  function [31:0] mask32;          // n = 1..32
    input [5:0] n;
    begin mask32 = 32'hFFFFFFFF >> (6'd32 - n); end
  endfunction

  // ------------------------------------------------------------------
  // state
  // ------------------------------------------------------------------
  reg [4:0]  pc_q;
  reg [31:0] x_q, y_q, osr_q, isr_q;
  reg [5:0]  osr_cnt_q, isr_cnt_q;
  reg [4:0]  dly_q;
  reg [7:0]  pins_q, dirs_q;
  reg [7:0]  irq_q;
  reg        irq_waiting_q;
  reg        exec_pend_q;   reg [15:0] exec_q;    // from OUT/MOV EXEC
  reg        hexec_pend_q;  reg [15:0] hexec_q;   // from host
  reg [15:0] crc_q;
  reg        stalled_q;

  // next-state
  reg [4:0]  pc_n;
  reg [31:0] x_n, y_n, osr_n, isr_n;
  reg [5:0]  osr_cnt_n, isr_cnt_n;
  reg [4:0]  dly_n;
  reg [7:0]  pins_n, dirs_n;
  reg [7:0]  irq_n;
  reg        irq_waiting_n;
  reg        exec_pend_n;   reg [15:0] exec_n;
  reg        hexec_pend_n;
  reg [15:0] crc_n;
  reg        stalled_n;

  // ------------------------------------------------------------------
  // instruction select + decode
  // ------------------------------------------------------------------
  wire       src_host = hexec_pend_q;
  wire       src_exec = !hexec_pend_q && exec_pend_q;
  wire [15:0] instr   = src_host ? hexec_q : (src_exec ? exec_q : imem_rdata);

  wire is_jmp, is_wait, is_in, is_out, is_push, is_pull, is_mov, is_irq, is_set, is_nop;
  wire [4:0] d_delay, d_side_data;
  wire d_side_valid;
  wire [2:0] f_hi; wire [4:0] f_lo;
  wire wait_pol; wire [1:0] wait_src;
  wire pp_if, pp_block;
  wire [1:0] mov_op; wire [2:0] mov_src;
  wire irq_clr_b, irq_wait_b;

  pio_decode u_dec (
    .instr(instr), .side_count(side_count), .side_en(side_en),
    .is_jmp(is_jmp), .is_wait(is_wait), .is_in(is_in), .is_out(is_out),
    .is_push(is_push), .is_pull(is_pull), .is_mov(is_mov), .is_irq(is_irq),
    .is_set(is_set), .is_nop(is_nop),
    .delay(d_delay), .side_valid(d_side_valid), .side_data(d_side_data),
    .f_hi(f_hi), .f_lo(f_lo), .wait_pol(wait_pol), .wait_src(wait_src),
    .pp_if(pp_if), .pp_block(pp_block), .mov_op(mov_op), .mov_src(mov_src),
    .irq_clr(irq_clr_b), .irq_wait(irq_wait_b)
  );

  // number of side-set data bits (excluding enable bit)
  wire [2:0] sc_clamped = (side_count > 3'd5) ? 3'd5 : side_count;
  wire [2:0] side_bits  = (side_en && sc_clamped != 0) ? sc_clamped - 3'd1 : sc_clamped;

  // ------------------------------------------------------------------
  // derived values
  // ------------------------------------------------------------------
  wire [5:0]  pull_th = (pull_thresh == 5'd0) ? 6'd32 : {1'b0, pull_thresh};
  wire [5:0]  push_th = (push_thresh == 5'd0) ? 6'd32 : {1'b0, push_thresh};
  wire [5:0]  nbits   = (f_lo == 5'd0) ? 6'd32 : {1'b0, f_lo};   // IN/OUT bit count
  wire [31:0] in_pins = {16'd0, rotr16(gpio_in, in_base)};
  wire        jpin    = gpio_in[jmp_pin];
  wire [2:0]  st_lvl  = status_sel ? rx_level : tx_level;
  wire [31:0] status  = ({1'b0, st_lvl} < {1'b0, status_n}) ? 32'hFFFFFFFF : 32'd0;
  wire        osre    = (osr_cnt_q >= pull_th);                  // OSR empty

  // execution step happens on a divider tick while enabled, or immediately
  // for a host EXEC while the SM is disabled
  wire active = en ? tick : hexec_pend_q;
  wire issue  = active && (!en || dly_q == 5'd0);

  // CRC step inputs: computed in their own block (only from current state)
  // so the main next-state block never feeds back into itself.
  reg  [31:0] crc_bits;
  reg  [5:0]  crc_nbits;
  reg  [31:0] crc_osr, crc_in_val;
  always @(*) begin
    crc_osr = (autopull && osre && !tx_empty) ? tx_rdata : osr_q;
    case (f_hi)
      3'd0: crc_in_val = in_pins;
      3'd1: crc_in_val = x_q;
      3'd2: crc_in_val = y_q;
      3'd6: crc_in_val = isr_q;
      3'd7: crc_in_val = osr_q;
      default: crc_in_val = 32'd0;
    endcase
    crc_in_val = crc_in_val & mask32(nbits);
    if (is_out) begin
      crc_bits  = out_shiftdir ? crc_osr : rev32(crc_osr);
      crc_nbits = nbits;
    end else if (is_in) begin
      crc_bits  = in_shiftdir ? crc_in_val : (rev32(crc_in_val) >> (6'd32 - nbits));
      crc_nbits = nbits;
    end else begin
      crc_bits  = 32'd0;
      crc_nbits = 6'd0;
    end
  end
  wire [15:0] crc_stepped;
  pio_crc u_crc (
    .crc_in(crc_q), .bits(crc_bits), .nbits(crc_nbits),
    .width_m1(crc_width_m1), .poly(crc_poly), .crc_out(crc_stepped)
  );

  // ------------------------------------------------------------------
  // execute
  // ------------------------------------------------------------------
  reg        stall, jump, exec_wr;
  reg [4:0]  jump_tgt;
  reg [31:0] data, osr_e, src_val, mov_val;
  reg [5:0]  osr_cnt_e, cnt_sum;
  reg        popped;
  reg [15:0] exec_wr_val;
  reg        cond;
  reg [31:0] isr_tmp;

  always @(*) begin
    // defaults: hold state
    pc_n = pc_q; x_n = x_q; y_n = y_q; osr_n = osr_q; isr_n = isr_q;
    osr_cnt_n = osr_cnt_q; isr_cnt_n = isr_cnt_q; dly_n = dly_q;
    pins_n = pins_q; dirs_n = dirs_q;
    irq_n = irq_q & ~irq_clear;
    irq_waiting_n = irq_waiting_q;
    exec_pend_n = exec_pend_q; exec_n = exec_q;
    hexec_pend_n = hexec_pend_q;
    crc_n = crc_q; stalled_n = stalled_q;
    tx_pop = 1'b0; rx_push = 1'b0; rx_wdata = isr_q;
    stall = 1'b0; jump = 1'b0; jump_tgt = 5'd0;
    exec_wr = 1'b0; exec_wr_val = 16'd0;
    data = 32'd0; osr_e = osr_q; osr_cnt_e = osr_cnt_q; popped = 1'b0;
    src_val = 32'd0; mov_val = 32'd0; cond = 1'b0; cnt_sum = 6'd0; isr_tmp = 32'd0;

    if (active && en && dly_q != 5'd0) begin
      // ---- delay cycles ----
      dly_n = dly_q - 5'd1;
    end else if (issue) begin
      // ---- instruction ----
      if (is_jmp) begin
        case (f_hi)
          3'd0: cond = 1'b1;
          3'd1: cond = (x_q == 32'd0);
          3'd2: begin cond = (x_q != 32'd0); x_n = x_q - 32'd1; end
          3'd3: cond = (y_q == 32'd0);
          3'd4: begin cond = (y_q != 32'd0); y_n = y_q - 32'd1; end
          3'd5: cond = (x_q != y_q);
          3'd6: cond = jpin;
          default: cond = !osre;
        endcase
        jump = cond; jump_tgt = f_lo;
      end

      else if (is_wait) begin
        case (wait_src)
          2'd0:    cond = gpio_in[f_lo[3:0]];
          2'd1:    cond = in_pins[{1'b0, f_lo[3:0]}];
          default: cond = irq_q[f_lo[2:0]];
        endcase
        if (cond != wait_pol) stall = 1'b1;
        else if (wait_src == 2'd2 && wait_pol) irq_n[f_lo[2:0]] = 1'b0;
      end

      else if (is_in) begin
        case (f_hi)
          3'd0: src_val = in_pins;
          3'd1: src_val = x_q;
          3'd2: src_val = y_q;
          3'd3: src_val = 32'd0;
          3'd6: src_val = isr_q;
          default: src_val = osr_q;   // 3'd7
        endcase
        src_val = src_val & mask32(nbits);
        if (in_shiftdir)
          isr_tmp = (nbits == 6'd32) ? src_val : ((isr_q >> nbits) | (src_val << (6'd32 - nbits)));
        else
          isr_tmp = (nbits == 6'd32) ? src_val : ((isr_q << nbits) | src_val);
        cnt_sum = isr_cnt_q + nbits;
        if (cnt_sum > 6'd32) cnt_sum = 6'd32;
        if (autopush && cnt_sum >= push_th) begin
          if (rx_full) stall = 1'b1;
          else begin
            rx_push = 1'b1; rx_wdata = isr_tmp;
            isr_n = 32'd0; isr_cnt_n = 6'd0;
          end
        end else begin
          isr_n = isr_tmp; isr_cnt_n = cnt_sum;
        end
        if (!stall && crc_src[1]) crc_n = crc_stepped;
      end

      else if (is_out) begin
        // autopull before OUT if the OSR is empty
        if (autopull && osre) begin
          if (tx_empty) stall = 1'b1;
          else begin
            osr_e = tx_rdata; osr_cnt_e = 6'd0; tx_pop = 1'b1; popped = 1'b1;
          end
        end
        if (!stall) begin
          if (out_shiftdir) begin
            data  = osr_e & mask32(nbits);
            osr_n = (nbits == 6'd32) ? 32'd0 : (osr_e >> nbits);
          end else begin
            data  = osr_e >> (6'd32 - nbits);
            osr_n = (nbits == 6'd32) ? 32'd0 : (osr_e << nbits);
          end
          cnt_sum = osr_cnt_e + nbits;
          if (cnt_sum > 6'd32) cnt_sum = 6'd32;
          osr_cnt_n = cnt_sum;
          case (f_hi)
            3'd0: pins_n = wr8(pins_q, out_base, out_count, data[7:0]);
            3'd1: x_n = data;
            3'd2: y_n = data;
            3'd3: ; // NULL
            3'd4: dirs_n = wr8(dirs_q, out_base, out_count, data[7:0]);
            3'd5: begin jump = 1'b1; jump_tgt = data[4:0]; end
            3'd6: begin isr_n = data; isr_cnt_n = nbits; end
            default: begin exec_wr = 1'b1; exec_wr_val = data[15:0]; end
          endcase
          // autopull refill after OUT, if the OSR became empty
          if (autopull && cnt_sum >= pull_th && !popped && !tx_empty) begin
            osr_n = tx_rdata; osr_cnt_n = 6'd0; tx_pop = 1'b1;
          end
          if (crc_src[0]) crc_n = crc_stepped;
        end
      end

      else if (is_push) begin
        if (pp_if && isr_cnt_q < push_th) begin
          // IfFull not met: no-op
        end else if (rx_full) begin
          if (pp_block) stall = 1'b1;
          else begin isr_n = 32'd0; isr_cnt_n = 6'd0; end   // data dropped
        end else begin
          rx_push = 1'b1; rx_wdata = isr_q;
          isr_n = 32'd0; isr_cnt_n = 6'd0;
        end
      end

      else if (is_pull) begin
        if ((pp_if || autopull) && !osre) begin
          // IfEmpty not met (or autopull with data still in OSR): no-op
        end else if (tx_empty) begin
          if (pp_block) stall = 1'b1;
          else begin osr_n = x_q; osr_cnt_n = 6'd0; end
        end else begin
          osr_n = tx_rdata; osr_cnt_n = 6'd0; tx_pop = 1'b1;
        end
      end

      else if (is_mov) begin
        case (mov_src)
          3'd0: src_val = in_pins;
          3'd1: src_val = x_q;
          3'd2: src_val = y_q;
          3'd3: src_val = 32'd0;
          3'd4: src_val = {16'd0, crc_q};        // ProtoEmu: CRC
          3'd5: src_val = status;
          3'd6: src_val = isr_q;
          default: src_val = osr_q;
        endcase
        case (mov_op)
          2'd1:    mov_val = ~src_val;
          2'd2:    mov_val = rev32(src_val);
          default: mov_val = src_val;
        endcase
        case (f_hi)
          3'd0: pins_n = wr8(pins_q, out_base, out_count, mov_val[7:0]);
          3'd1: x_n = mov_val;
          3'd2: y_n = mov_val;
          3'd3: crc_n = mov_val[15:0];          // ProtoEmu: CRC
          3'd4: begin exec_wr = 1'b1; exec_wr_val = mov_val[15:0]; end
          3'd5: begin jump = 1'b1; jump_tgt = mov_val[4:0]; end
          3'd6: begin isr_n = mov_val; isr_cnt_n = 6'd0; end
          default: begin osr_n = mov_val; osr_cnt_n = 6'd0; end
        endcase
      end

      else if (is_irq) begin
        if (irq_clr_b) irq_n[f_lo[2:0]] = 1'b0;
        else if (irq_wait_b) begin
          if (!irq_waiting_q) begin
            irq_n[f_lo[2:0]] = 1'b1; irq_waiting_n = 1'b1; stall = 1'b1;
          end else if (irq_q[f_lo[2:0]]) begin
            stall = 1'b1;
          end else begin
            irq_waiting_n = 1'b0;
          end
        end else irq_n[f_lo[2:0]] = 1'b1;
      end

      else if (is_set) begin
        case (f_hi)
          3'd0: pins_n = wr8(pins_q, set_base, {1'b0, set_count}, {3'd0, f_lo});
          3'd1: x_n = {27'd0, f_lo};
          3'd2: y_n = {27'd0, f_lo};
          default: dirs_n = wr8(dirs_q, set_base, {1'b0, set_count}, {3'd0, f_lo}); // 3'd4
        endcase
      end
      // else: NOP (incl. reserved encodings)

      // ---- side-set: applied on the first cycle, even if stalling.
      //      Applied after the instruction's own pin write so side-set wins
      //      when both touch the same pin (RP2040 priority).
      if (d_side_valid) begin
        if (side_pindir) dirs_n = wr8(dirs_n, side_base, {1'b0, side_bits}, {3'd0, d_side_data});
        else             pins_n = wr8(pins_n, side_base, {1'b0, side_bits}, {3'd0, d_side_data});
      end

      // ---- completion: PC, delay, exec bookkeeping ----
      stalled_n = stall;
      if (!stall) begin
        if (jump)
          pc_n = jump_tgt;
        else if (!src_host && !src_exec)
          pc_n = (pc_q == wrap_top) ? wrap_bottom : pc_q + 5'd1;
        // exec'd instructions do not advance PC unless they jump

        // delay: an instruction that writes EXEC has its own delay ignored
        dly_n = (exec_wr || !en) ? 5'd0 : d_delay;

        if (src_host)      hexec_pend_n = 1'b0;
        else if (src_exec) exec_pend_n  = 1'b0;
        if (exec_wr) begin exec_pend_n = 1'b1; exec_n = exec_wr_val; end
      end
    end

    // host EXEC request (takes priority; latched until executed)
    if (hexec_req) hexec_pend_n = 1'b1;

    if (restart) begin
      pc_n = 5'd0; dly_n = 5'd0; osr_cnt_n = 6'd32; isr_cnt_n = 6'd0; isr_n = 32'd0;
      exec_pend_n = 1'b0; irq_waiting_n = 1'b0; stalled_n = 1'b0;
    end
  end

  // ------------------------------------------------------------------
  // registers
  // ------------------------------------------------------------------
  always @(posedge clk) begin
    if (!rst_n) begin
      pc_q <= 5'd0; x_q <= 32'd0; y_q <= 32'd0; osr_q <= 32'd0; isr_q <= 32'd0;
      osr_cnt_q <= 6'd32; isr_cnt_q <= 6'd0; dly_q <= 5'd0;
      pins_q <= 8'd0; dirs_q <= 8'd0; irq_q <= 8'd0; irq_waiting_q <= 1'b0;
      exec_pend_q <= 1'b0; exec_q <= 16'd0; hexec_pend_q <= 1'b0; hexec_q <= 16'd0;
      crc_q <= 16'd0; stalled_q <= 1'b0;
    end else begin
      pc_q <= pc_n; x_q <= x_n; y_q <= y_n; osr_q <= osr_n; isr_q <= isr_n;
      osr_cnt_q <= osr_cnt_n; isr_cnt_q <= isr_cnt_n; dly_q <= dly_n;
      pins_q <= pins_n; dirs_q <= dirs_n; irq_q <= irq_n; irq_waiting_q <= irq_waiting_n;
      exec_pend_q <= exec_pend_n; exec_q <= exec_n; hexec_pend_q <= hexec_pend_n;
      crc_q <= crc_n; stalled_q <= stalled_n;
      if (hexec_req) hexec_q <= hexec_instr;
    end
  end

  assign pc         = pc_q;
  assign pins_out   = pins_q;
  assign pins_oe    = dirs_q;
  assign irq_flags  = irq_q;
  assign stalled    = stalled_q;
  assign crc_value  = crc_q;
  assign hexec_busy = hexec_pend_q;

  wire _unused = &{1'b0, is_nop, src_val[31:16] & 16'h0};
endmodule
