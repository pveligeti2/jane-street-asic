/*
 * Copyright (c) 2026 Praneeth Veligeti
 * SPDX-License-Identifier: Apache-2.0
 *
 * ProtoEmu: a firmware-programmable protocol emulator.
 * One RP2040-PIO-compatible state machine + hardware CRC snoop unit,
 * loaded and fed by the host over SPI.
 *
 * Pins:
 *   ui_in[0]     SPI SCK  (host -> chip)
 *   ui_in[1]     SPI CS_n
 *   ui_in[2]     SPI MOSI
 *   ui_in[7:3]   extra SM inputs (GPIO 8..12)
 *   uo_out[0]    SPI MISO
 *   uo_out[1]    SM enabled
 *   uo_out[2]    SM stalled
 *   uo_out[3]    TX FIFO full
 *   uo_out[4]    RX FIFO not empty
 *   uo_out[5]    IRQ flag 0
 *   uo_out[6]    IRQ flag 1
 *   uo_out[7]    SM tick (debug)
 *   uio[7:0]     SM GPIO 0..7 (uio_oe = pindirs)
 */
`default_nettype none

module tt_um_pveligeti_protoemu (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);
  // ---------------- host SPI ----------------
  wire       miso;
  wire [7:0] spi_rx_byte, spi_tx_byte;
  wire       spi_rx_valid, spi_cs_start, spi_cs_active;

  spi_slave u_spi (
    .clk(clk), .rst_n(rst_n),
    .sck(ui_in[0]), .cs_n(ui_in[1]), .mosi(ui_in[2]), .miso(miso),
    .tx_byte(spi_tx_byte), .rx_byte(spi_rx_byte), .rx_valid(spi_rx_valid),
    .cs_start(spi_cs_start), .cs_active(spi_cs_active)
  );

  // ---------------- command decoder + config ----------------
  wire        imem_we;  wire [4:0] imem_waddr; wire [15:0] imem_wdata;
  wire        txf_push; wire [31:0] txf_wdata;
  wire        rxf_pop;
  wire        sm_en, sm_restart, fifo_clear, hexec_req;
  wire [15:0] hexec_instr;
  wire [7:0]  irq_clear, irq_flags, status;
  wire [15:0] cfg0, cfg1, cfg2, cfg3, cfg4, cfg5, cfg6, cfg7;
  wire [4:0]  pc;
  wire [15:0] crc_value;

  wire [31:0] txf_rdata, rxf_rdata, rxf_wdata;
  wire        txf_empty, txf_full, rxf_empty, rxf_full, txf_pop, rxf_push;
  wire [2:0]  txf_level, rxf_level;
  wire        stalled, hexec_busy;

  host_cmd u_host (
    .clk(clk), .rst_n(rst_n),
    .rx_byte(spi_rx_byte), .rx_valid(spi_rx_valid), .cs_start(spi_cs_start),
    .tx_byte(spi_tx_byte),
    .imem_we(imem_we), .imem_waddr(imem_waddr), .imem_wdata(imem_wdata),
    .txf_push(txf_push), .txf_wdata(txf_wdata), .txf_full(txf_full),
    .rxf_pop(rxf_pop), .rxf_rdata(rxf_rdata), .rxf_empty(rxf_empty),
    .sm_en(sm_en), .sm_restart(sm_restart), .fifo_clear(fifo_clear),
    .hexec_req(hexec_req), .hexec_instr(hexec_instr), .irq_clear(irq_clear),
    .status(status), .irq_flags(irq_flags), .pc(pc), .crc(crc_value),
    .cfg0(cfg0), .cfg1(cfg1), .cfg2(cfg2), .cfg3(cfg3),
    .cfg4(cfg4), .cfg5(cfg5), .cfg6(cfg6), .cfg7(cfg7)
  );

  // ---------------- storage ----------------
  wire [15:0] imem_rdata;
  pio_imem u_imem (
    .clk(clk), .we(imem_we), .waddr(imem_waddr), .wdata(imem_wdata),
    .raddr(pc), .rdata(imem_rdata)
  );

  pio_fifo #(.WIDTH(32), .DEPTH(4), .AW(2)) u_txf (
    .clk(clk), .rst_n(rst_n), .clear(fifo_clear),
    .push(txf_push), .wdata(txf_wdata), .pop(txf_pop), .rdata(txf_rdata),
    .empty(txf_empty), .full(txf_full), .level(txf_level)
  );

  pio_fifo #(.WIDTH(32), .DEPTH(4), .AW(2)) u_rxf (
    .clk(clk), .rst_n(rst_n), .clear(fifo_clear),
    .push(rxf_push), .wdata(rxf_wdata), .pop(rxf_pop), .rdata(rxf_rdata),
    .empty(rxf_empty), .full(rxf_full), .level(rxf_level)
  );

  // ---------------- clock divider ----------------
  wire tick;
  pio_clkdiv u_div (.clk(clk), .rst_n(rst_n), .en(sm_en), .div(cfg0), .tick(tick));

  // ---------------- pin inputs ----------------
  wire [15:0] gpio_in;
  pio_sync #(.W(13)) u_gsync (
    .clk(clk), .rst_n(rst_n), .d({ui_in[7:3], uio_in}), .q(gpio_in[12:0])
  );
  assign gpio_in[15:13] = 3'd0;

  // ---------------- state machine ----------------
  wire [7:0] pins_out, pins_oe;
  pio_sm u_sm (
    .clk(clk), .rst_n(rst_n), .en(sm_en), .tick(tick), .restart(sm_restart),
    .hexec_req(hexec_req), .hexec_instr(hexec_instr),
    .pc(pc), .imem_rdata(imem_rdata),
    .wrap_bottom(cfg1[4:0]), .wrap_top(cfg1[12:8]),
    .jmp_pin(cfg2[3:0]), .side_en(cfg2[4]), .side_pindir(cfg2[5]),
    .status_n(cfg2[10:8]), .status_sel(cfg2[11]),
    .autopull(cfg3[0]), .autopush(cfg3[1]),
    .out_shiftdir(cfg3[2]), .in_shiftdir(cfg3[3]),
    .pull_thresh(cfg3[8:4]), .push_thresh(cfg3[13:9]),
    .out_base(cfg4[2:0]), .out_count(cfg4[7:4]),
    .set_base(cfg4[10:8]), .set_count(cfg4[14:12]),
    .side_base(cfg5[2:0]), .side_count(cfg5[6:4]), .in_base(cfg5[11:8]),
    .crc_poly(cfg6), .crc_width_m1(cfg7[4:0]), .crc_src(cfg7[9:8]),
    .tx_rdata(txf_rdata), .tx_empty(txf_empty), .tx_level(txf_level), .tx_pop(txf_pop),
    .rx_push(rxf_push), .rx_wdata(rxf_wdata), .rx_full(rxf_full), .rx_level(rxf_level),
    .gpio_in(gpio_in), .pins_out(pins_out), .pins_oe(pins_oe),
    .irq_flags(irq_flags), .irq_clear(irq_clear),
    .stalled(stalled), .crc_value(crc_value), .hexec_busy(hexec_busy)
  );

  assign status = {rxf_full, rxf_empty, txf_full, txf_empty,
                   |irq_flags, hexec_busy, stalled, sm_en};

  // ---------------- outputs ----------------
  assign uo_out  = {tick, irq_flags[1], irq_flags[0], !rxf_empty,
                    txf_full, stalled, sm_en, miso};
  assign uio_out = pins_out;
  // cfg2[12] = oe_invert: pindir 1 releases the pin (open-drain style, as
  // RP2040 GPIO OE-override invert used by the pico-examples I2C driver)
  assign uio_oe  = pins_oe ^ {8{cfg2[12]}};

  wire _unused = &{ena, spi_cs_active, cfg2[15:13], cfg2[7:6], cfg1[15:13], cfg1[7:5], cfg3[15:14], cfg4[15], cfg4[11], cfg4[3],
                   cfg5[15:12], cfg5[7], cfg5[3], cfg7[15:10], cfg7[7:5], 1'b0};
endmodule
