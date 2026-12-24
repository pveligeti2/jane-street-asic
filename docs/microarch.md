# ProtoEmu microarchitecture

ProtoEmu is a firmware-programmable protocol engine: one state machine that runs
**unmodified RP2040 PIO programs**, plus a **hardware CRC snoop unit** that
closes the gap PIO has for CRC-protected protocols (USB, CAN, SD). A host
(any microcontroller or a USB-SPI adapter) loads programs and moves data over
an SPI slave port.

## Block diagram

```
            ui_in[2:0]                                   uio[7:0] (GPIO0-7)
  host ── SPI ──► spi_slave ──► host_cmd ──┬──► pio_imem (32x16) ──instr──┐   ▲
         ◄── MISO ◄──────────────┘         ├──► config regs (8x16)        │   │ pins/pindirs
                                           ├──► TX FIFO (4x32) ──► ┌──────▼───┴──┐
                                           ◄─── RX FIFO (4x32) ◄── │   pio_sm    │◄── gpio_in
                                           └──► ctrl / EXEC / IRQ ►│ (+pio_decode│    (2-FF sync,
                                                                   │  +pio_crc)  │     uio + ui[7:3])
                       pio_clkdiv ──tick──────────────────────────►└─────────────┘
```

* One clock domain (10 MHz target). `pio_clkdiv` produces a 1-cycle **enable**
  (`tick`), never a derived clock.
* Single-cycle core: fetch, decode and execute of one instruction per tick.
* All asynchronous inputs (SPI pins, GPIO) go through 2-flip-flop synchronizers.

## Modules

| File | Role |
|---|---|
| `src/project.v` | Top level `tt_um_pveligeti_protoemu`: pin mapping, wiring |
| `src/spi_slave.v` | SPI mode 0 byte interface (SCK <= clk/8) |
| `src/host_cmd.v` | Command decoder, configuration registers, FIFO/EXEC/IRQ access |
| `src/pio_imem.v` | 32 x 16-bit instruction memory (flip-flops) |
| `src/pio_fifo.v` | 4 x 32-bit first-word-fall-through FIFO (TX and RX) |
| `src/pio_clkdiv.v` | Integer clock divider (tick enable) |
| `src/pio_sync.v` | 2-FF input synchronizer |
| `src/pio_sm.v` | The state machine: all PIO instructions, stalls, side-set, wrap, autopull/push, IRQ, EXEC |
| `src/pio_decode.v` | Combinational instruction decoder (reserved encodings -> NOP) |
| `src/pio_crc.v` | Combinational CRC step: up to 32 bits/cycle, width 1..16, programmable polynomial |

## Host command protocol (SPI mode 0, MSB first, one command per CS_n low)

| Command | Payload | Action |
|---|---|---|
| `0x10` | addr, hi, lo | `imem[addr[4:0]] <= {hi,lo}` |
| `0x2r` | hi, lo | config register `r` (0..7) `<= {hi,lo}` |
| `0x30` | b3, b2, b1, b0 | push 32-bit word into TX FIFO (dropped if full) |
| `0x40` | c | `c[0]` enable SM, `c[1]` restart (pulse), `c[2]` clear FIFOs (pulse) |
| `0x50` | hi, lo | execute instruction `{hi,lo}` immediately (like RP2040 `SMx_INSTR`) |
| `0x60` | 4 dummy bytes | pop RX FIFO; word returned MSB first on MISO (0 if empty) |
| `0x70` | 2 dummy bytes | read status byte, then IRQ flags |
| `0x80` | mask | clear IRQ flags (write 1 to clear) |
| `0x90` | 3 dummy bytes | read debug: PC, CRC[15:8], CRC[7:0] |

Status byte: `{rx_full, rx_empty, tx_full, tx_empty, irq_any, exec_busy, stalled, enabled}`.

## Configuration registers

| Reg | Name | Bits |
|---|---|---|
| 0 | CLKDIV | `[15:0]` SM tick every N clocks (0 behaves as 1). Reset 1 |
| 1 | WRAP | `[4:0]` wrap_bottom, `[12:8]` wrap_top. Reset 0x1F00 |
| 2 | EXECCTRL | `[3:0]` jmp_pin, `[4]` side_en (opt), `[5]` side_pindir, `[10:8]` status_n, `[11]` status_sel (0 TX / 1 RX level), `[12]` **oe_invert** |
| 3 | SHIFTCTRL | `[0]` autopull, `[1]` autopush, `[2]` out_shiftdir (1=right), `[3]` in_shiftdir (1=right), `[8:4]` pull_thresh, `[13:9]` push_thresh (0 = 32). Reset 0x000C |
| 4 | PINCTRL_A | `[2:0]` out_base, `[7:4]` out_count (0..8), `[10:8]` set_base, `[14:12]` set_count (0..5) |
| 5 | PINCTRL_B | `[2:0]` sideset_base, `[6:4]` sideset_count (0..5, **includes** the enable bit), `[11:8]` in_base (0..15) |
| 6 | CRC_POLY | `[15:0]` polynomial without the implicit top term |
| 7 | CRC_CTRL | `[4:0]` width-1 (0..15), `[9:8]` crc_src: bit0 snoop OUT, bit1 snoop IN |

## Pins

| Pin | Use |
|---|---|
| `ui_in[0..2]` | SPI SCK, CS_n, MOSI |
| `ui_in[3..7]` | extra SM inputs: GPIO 8..12 (for IN / WAIT / JMP PIN) |
| `uo_out[0]` | SPI MISO |
| `uo_out[1..7]` | SM enabled, stalled, TX FIFO full, RX FIFO not empty, IRQ0, IRQ1, tick |
| `uio[0..7]` | SM GPIO 0..7: `uio_out` = pin values, `uio_oe` = pindirs (`^ oe_invert`) |

Input GPIO space is 16 wide: `{3'b0, ui_in[7:3], uio_in[7:0]}`. Output GPIO
space is 8 wide; pin ranges wrap modulo 8 (RP2040 wraps modulo 32).

## Execution rules (per SM tick)

1. Delay counter non-zero → decrement, nothing else.
2. Instruction source priority: host EXEC (cmd 0x50) > OUT/MOV EXEC > `imem[pc]`.
3. Side-set is applied on the instruction's first cycle **even if it stalls**,
   and after the instruction's own pin write (side-set wins on conflict).
4. Stall (blocking PULL on empty, blocking PUSH / autopush on full, WAIT not
   met, IRQ wait, OUT with autopull on empty) → PC held, delay not loaded.
5. Otherwise: PC ← jump target, or `wrap_bottom` if PC == `wrap_top`, or PC+1.
   EXECed instructions do not advance PC unless they jump. Delay loaded,
   except for an instruction that writes EXEC (its delay is ignored).

## ProtoEmu extension: CRC snoop unit

* Lives entirely in encodings RP2040 marks **reserved**, so every PIO program still runs.
* `mov crc, <src>` (MOV dest `011`) writes the CRC register; `mov <dst>, crc`
  (MOV source `100`) reads it. `mov crc, ~null` initializes to all ones.
* When enabled (`crc_src`), every bit shifted by OUT and/or IN is absorbed in
  wire order, up to 32 bits per instruction, with no extra cycles.
* Standard MSB-first LFSR, width 1..16, programmable polynomial — covers
  CRC5-USB (`0x05`, width 5), CRC-16/USB (`0x8005`), CRC-15-CAN (`0x4599`, width 15).
  Bit-reflection / final inversion are done in firmware with MOV's bit-reverse
  and invert ops (or by the host).
* Assembler support: `tools/protoemu_asm.py`. Demo: `programs/crc_frame.pio`.

## Deviations from RP2040 PIO (documented, intentional)

| Area | ProtoEmu | RP2040 |
|---|---|---|
| State machines | 1 | 4 per block |
| Clock divider | integer only | 16.8 fractional |
| GPIO | 8 outputs, 13 inputs | 32 |
| Reserved encodings | execute as NOP | undefined |
| MOV dest 011 / src 100 | CRC register | reserved |
| Autopull | refills before/after OUT only (not in the background during other instructions) | also background refill |
| PULL with autopull | no-op while OSR not empty | no-op when OSR full |
| Non-blocking PUSH on full RX FIFO | data dropped, ISR cleared | same (flag set) |
| Host EXEC | waits for the current delay to finish | immediate |
| `oe_invert` | one global bit | per-GPIO override |
| IRQ | 8 flags, host can read/clear; `rel` ignored (1 SM) | shared across SMs |
| FIFO join, DMA, `SM_RESTART` details | not implemented / simplified (restart sets PC=0, OSR empty, clears ISR, delay, pending EXEC) | |

## Area (Yosys generic synthesis, pre-place-and-route)

About 11.6K generic cells, 1.37K flip-flops, ~36% of the 32K-cell budget.
Largest blocks: `pio_sm` 5.9K, `pio_crc` 3.1K (32-bit-per-cycle unroll — can be
cut to 8 or 16 bits/cycle if routing gets tight), `pio_imem` 1.1K.
