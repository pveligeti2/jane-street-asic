<!---
This file is used to generate your project datasheet.
-->

## How it works

ProtoEmu is a tiny programmable I/O processor. Instead of fixed UART/SPI/I2C
blocks, it runs small firmware programs that wiggle and sample pins with
cycle-exact timing, so new protocols can be added after the chip is made.

* **Core:** one state machine that is binary-compatible with the Raspberry Pi
  RP2040 PIO (JMP, WAIT, IN, OUT, PUSH, PULL, MOV, IRQ, SET; delay, side-set,
  wrap, autopull/autopush). Programs from `raspberrypi/pico-examples` run
  unmodified.
* **Memory:** 32-instruction program memory, 4-word TX and RX FIFOs.
* **Novelty — CRC snoop unit:** a hardware CRC (width 1..16, any polynomial)
  absorbs every bit the program shifts out or in, at no cycle cost. Firmware
  reads/writes it with `mov ..., crc` / `mov crc, ...`, which use encodings
  the RP2040 reserves, so compatibility is kept. This is the missing piece
  for CRC-protected protocols such as USB, CAN and SD.
* **Host interface:** SPI slave (mode 0, up to clk/8) to load programs, write
  configuration, push/pop FIFO data, execute single instructions and read status.

Full details: `docs/microarch.md` (architecture, command set, registers) and
`docs/isa.md` (instruction set).

## How to test

1. Clock at 10 MHz, hold reset low then high.
2. From a microcontroller (e.g. the RP2040 on the Tiny Tapeout demo board),
   bit-bang SPI mode 0 on `ui_in[0]` (SCK), `ui_in[1]` (CS_n), `ui_in[2]`
   (MOSI), reading MISO on `uo_out[0]`. Keep SCK at or below 1.25 MHz.
3. Load a program, e.g. UART TX (`9fa0 f727 6001 0642`):
   for each word send `10 <addr> <hi> <lo>`.
4. Configure: `20 00 0B` (CLKDIV = 11 → 113.6 kbaud with 8 ticks/bit),
   `22 00 10` (side-set optional), `24 00 10` (OUT pin 0, 1 pin),
   `25 00 20` (side-set pin 0, 2 bits incl. enable), `21 03 00` (wrap 0..3).
5. Make GPIO0 an output, high: `24 10 10` then `50 E0 01` (`set pins, 1`),
   `50 E0 81` (`set pindirs, 1`), then restore `24 00 10`.
6. Enable with `40 01`, push bytes with `30 00 00 00 <byte>`; they appear as
   8N1 serial on `uio[0]`.

The cocotb tests in `test/` do exactly this for UART TX, UART RX, SPI, I2C and
the CRC unit (`programs/*.pio`).

## External hardware

A host microcontroller for the SPI port (the Tiny Tapeout demo board RP2040
works). Depending on the protocol: a USB-UART adapter, an SPI device, or I2C
pull-up resistors on the two I2C pins.
