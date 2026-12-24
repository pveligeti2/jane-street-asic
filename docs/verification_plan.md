# Verification plan (owner: Praneeth)

Jane Street judges "novel design **and verification methodology**", naming
formal methods, constrained-random tests and AI-assisted verification. This
plan is the differentiator. Items are in priority order; each produces numbers
and bugs for the final write-up (`docs/bug_log.md`).

## Already in place (smoke level)

`test/test.py` — 7 directed tests through the real pins (SPI host port):
UART TX, UART RX, SPI loopback, I2C write (START, 3 bytes, ACK, STOP),
CRC-16/USB snoop vs reference, CRC frame firmware, datasheet byte replay.
Run: `cd test && make`. All pass on RTL.

## Decoder sweep completed on December 24, 2026

The SystemVerilog checker in `verif/decode/check.sv` passed 786,432 cases
with Icarus. It enumerates 65,536 words at each side-set count from 0 to 5
with the optional enable off and on. It checks the one-hot instruction
classification including reserved NOPs, operand fields, delay, side-set data
and validity against the local ISA tables. This checks decoding only.
Execution, timing and RP2040 conformance require separate tests.

Run from the repository root with Icarus and Python dependencies installed.
The Python runner handles spaces in the checkout path.

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r test/requirements.txt
.venv/bin/python test/run_rtl.py
iverilog -g2012 -s check -o test/sim_build/decode src/pio_decode.v verif/decode/check.sv
vvp test/sim_build/decode
```

## To do

### P2 — Golden model (2-3 evenings)
Python instruction-set simulator of one state machine (`model/pio_model.py`):
PC, X, Y, OSR/ISR + counts, delay, pins, pindirs, FIFOs, IRQ, CRC. Same
execution rules as `docs/microarch.md`. In cocotb, instantiate `pio_sm`
directly (testbench drives `instr`, FIFOs, `gpio_in`) and compare
architectural state **every tick**. Optional second opinion: an existing
open-source RP2040 PIO emulator in Python, to cross-check the model.

### P3 — Constrained-random programs (2 evenings, reuses P2)
Generate random 32-instruction programs + random config + random FIFO/pin
stimulus; compare RTL vs model for N cycles. Constrain away programs that
only spin. Track coverage: every opcode x every sub-mode (JMP conditions,
IN/OUT sources/destinations, MOV ops, PUSH/PULL IfFull/IfEmpty/Block, stalls,
EXEC, wrap, side-set during stall, autopull/autopush thresholds).

### P4 — Formal properties with SymbiYosys (2 evenings)
Candidates (immediate assertions under `ifdef FORMAL`):
1. `pio_clkdiv`: tick period is exactly `max(div,1)`.
2. `pio_fifo`: count never exceeds DEPTH; pop from empty / push to full never corrupts.
3. `pio_sm`: delay is exact — after an instruction with delay D completes, the next instruction issues exactly D ticks later.
4. `pio_sm`: side-set value is on the pins in the first cycle even if the instruction stalls.
5. `pio_sm`: reserved encodings change no architectural state except PC/delay.
6. `pio_sm`: `jmp x--` loop body runs exactly X+1 times.
Existing example to copy: `formal/uart_tx.sby`.

### P5 — Protocol depth (as time allows)
UART RX with baud mismatch (±2%) and glitches; SPI CPHA=1; I2C read, NAK
handling (IRQ + host clear), clock stretching (slave holds SCL low); CRC5-USB
and CRC-15-CAN widths; IN-side CRC snooping.

### P6 — Gate level
The GitHub `gds` workflow runs `test/` on the synthesized netlist (`gl_test`).
Keep it green; note any RTL-vs-GL mismatch in the bug log.

## Known untested features (start here for bugs)

IRQ wait + host clear, `wait irq`, MOV STATUS, OUT PC / OUT ISR, PUSH IfFull,
PULL non-blocking (OSR <- X), `jmp !osre`, `jmp pin`, IN-side CRC, CRC widths
other than 16, restart command, FIFO clear command, host EXEC while a delay is
running, pin-range wraparound modulo 8.
