# SPDX-FileCopyrightText: © 2026 Praneeth Veligeti
# SPDX-License-Identifier: Apache-2.0
"""ProtoEmu smoke tests.

Each test drives the chip only through its pins: programs and configuration are
loaded over the host SPI port, and the protocol waveforms are checked on uio.
The PIO programs are the unmodified ones from raspberrypi/pico-examples.

These are *smoke* tests (one directed scenario per protocol). The full
verification plan (exhaustive decoder check, golden-model comparison,
constrained-random programs, formal properties) lives in verif/.
"""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

from protoemu import (Config, Host, assemble, enc_jmp, enc_mov, enc_set,
                      load_program_file, reset_dut)

CLK_NS = 100  # 10 MHz

UART_TX = """
.program uart_tx
.side_set 1 opt
    pull       side 1 [7]
    set x, 7   side 0 [7]
bitloop:
    out pins, 1
    jmp x-- bitloop   [6]
"""

UART_RX = """
.program uart_rx_mini
    wait 0 pin 0
    set x, 7 [10]
bitloop:
    in pins, 1
    jmp x-- bitloop [6]
"""

SPI_CPHA0 = """
.program spi_cpha0
.side_set 1
    out pins, 1 side 0 [1]
    in pins, 1  side 1 [1]
"""

I2C = """
.program i2c
.side_set 1 opt pindirs
do_nack:
    jmp y-- entry_point
    irq wait 0 rel
do_byte:
    set x, 7
bitloop:
    out pindirs, 1         [7]
    nop             side 1 [2]
    wait 1 pin, 1          [4]
    in pins, 1             [7]
    jmp x-- bitloop side 0 [7]
    out pindirs, 1         [7]
    nop             side 1 [7]
    wait 1 pin, 1          [7]
    jmp pin do_nack side 0 [2]
public entry_point:
.wrap_target
    out x, 6
    out y, 1
    jmp !x do_byte
    out null, 32
do_exec:
    out exec, 16
    jmp x-- do_exec
.wrap
"""


async def start(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns").start())
    await reset_dut(dut)
    return Host(dut)


async def set_pindirs(host, cfg, base, count, value):
    """Set pin directions with a host-EXECed `set pindirs` (like the SDK does)."""
    saved = (cfg.set_base, cfg.set_count)
    cfg.set_base, cfg.set_count = base, count
    await host.write_cfg(4, cfg.regs()[4])
    await host.exec(enc_set(4, value))
    cfg.set_base, cfg.set_count = saved
    await host.write_cfg(4, cfg.regs()[4])


async def set_pins(host, cfg, base, count, value):
    saved = (cfg.set_base, cfg.set_count)
    cfg.set_base, cfg.set_count = base, count
    await host.write_cfg(4, cfg.regs()[4])
    await host.exec(enc_set(0, value))
    cfg.set_base, cfg.set_count = saved
    await host.write_cfg(4, cfg.regs()[4])


async def uart_capture(dut, pin, clks_per_bit, nbytes):
    """Independent UART receiver on uio_out[pin]: mid-bit sampling."""
    got = []
    while len(got) < nbytes:
        while (int(dut.uio_out.value) >> pin) & 1:          # wait for start bit
            await RisingEdge(dut.clk)
        await ClockCycles(dut.clk, clks_per_bit // 2)
        assert ((int(dut.uio_out.value) >> pin) & 1) == 0, "glitch on start bit"
        b = 0
        for i in range(8):
            await ClockCycles(dut.clk, clks_per_bit)
            b |= ((int(dut.uio_out.value) >> pin) & 1) << i
        await ClockCycles(dut.clk, clks_per_bit)
        assert (int(dut.uio_out.value) >> pin) & 1, "missing stop bit"
        got.append(b)
    return got


@cocotb.test()
async def test_uart_tx(dut):
    """pico-examples uart_tx: bytes pushed by the host appear on GPIO0 as 8N1."""
    host = await start(dut)
    prog = assemble(UART_TX)
    await host.load(prog.assembled)

    cfg = Config()
    cfg.apply_program(prog)
    cfg.clkdiv = 11                       # 8 ticks/bit -> 88 clocks/bit
    cfg.out_base, cfg.out_count = 0, 1
    cfg.side_base = 0
    await host.configure(cfg)
    await set_pins(host, cfg, 0, 1, 1)    # idle high
    await set_pindirs(host, cfg, 0, 1, 1)  # output

    msg = b"Hi PIO!"
    cap = cocotb.start_soon(uart_capture(dut, 0, 88, len(msg)))
    await host.ctrl(enable=1)
    for c in msg:
        await host.push(c)
    got = await cap
    dut._log.info(f"UART TX received: {bytes(got)!r}")
    assert bytes(got) == msg


@cocotb.test()
async def test_uart_rx(dut):
    """pico-examples uart_rx_mini: bytes driven on GPIO3 end up in the RX FIFO."""
    host = await start(dut)
    prog = assemble(UART_RX)
    await host.load(prog.assembled)

    cfg = Config()
    cfg.apply_program(prog)
    cfg.clkdiv = 11
    cfg.in_base = 3
    cfg.autopush, cfg.push_thresh = 1, 8
    await host.configure(cfg)

    dut.uio_in.value = 0xFF               # line idle high
    await host.ctrl(enable=1)
    await ClockCycles(dut.clk, 200)

    msg = b"ok!"
    for c in msg:
        frame = [0] + [(c >> i) & 1 for i in range(8)] + [1]
        for bit in frame:
            dut.uio_in.value = 0xF7 | (bit << 3)
            await ClockCycles(dut.clk, 88)
        await ClockCycles(dut.clk, 88)
    got = []
    for _ in msg:
        w = await host.pop()
        got.append(w >> 24)               # IN shifts right: byte lands in [31:24]
    dut._log.info(f"UART RX FIFO: {bytes(got)!r}")
    assert bytes(got) == msg


@cocotb.test()
async def test_spi_loopback(dut):
    """pico-examples spi_cpha0 with MOSI (GPIO1) looped back to MISO (GPIO2)."""
    host = await start(dut)
    prog = assemble(SPI_CPHA0)
    await host.load(prog.assembled)

    cfg = Config()
    cfg.apply_program(prog)
    cfg.clkdiv = 4
    cfg.side_base = 0                     # SCK  = GPIO0
    cfg.out_base, cfg.out_count = 1, 1    # MOSI = GPIO1
    cfg.in_base = 2                       # MISO = GPIO2
    cfg.out_shiftdir = cfg.in_shiftdir = 0  # MSB first
    cfg.autopull = cfg.autopush = 1
    cfg.pull_thresh = cfg.push_thresh = 8
    await host.configure(cfg)
    await set_pindirs(host, cfg, 0, 2, 0b11)  # SCK, MOSI outputs

    async def loopback():
        while True:
            await RisingEdge(dut.clk)
            mosi = (int(dut.uio_out.value) >> 1) & 1
            dut.uio_in.value = mosi << 2

    cocotb.start_soon(loopback())
    await host.ctrl(enable=1)
    data = [0xA5, 0x3C, 0x00, 0xFF]
    for b in data:
        await host.push(b * 0x01010101)   # SDK 8-bit write replicates the byte
    await ClockCycles(dut.clk, 600)
    got = [(await host.pop()) & 0xFF for _ in data]
    dut._log.info(f"SPI loopback: sent {data} got {got}")
    assert got == data


class I2CSlave:
    """Open-drain bus model with an ACKing write-only slave."""

    def __init__(self, dut, sda=2, scl=3):
        self.dut, self.sda, self.scl = dut, sda, scl
        self.bytes, self.starts, self.stops = [], 0, 0
        self.ack_low = False

    def lines(self):
        oe = int(self.dut.uio_oe.value)
        out = int(self.dut.uio_out.value)
        m_sda_low = ((oe >> self.sda) & 1) and not ((out >> self.sda) & 1)
        m_scl_low = ((oe >> self.scl) & 1) and not ((out >> self.scl) & 1)
        sda = 0 if (m_sda_low or self.ack_low) else 1
        scl = 0 if m_scl_low else 1
        return sda, scl

    async def run(self):
        psda, pscl = 1, 1
        bit, nbits, active = 0, 0, False
        while True:
            await RisingEdge(self.dut.clk)
            sda, scl = self.lines()
            self.dut.uio_in.value = (sda << self.sda) | (scl << self.scl)
            if pscl and scl and psda and not sda:      # START
                self.starts += 1
                active, nbits, bit = True, 0, 0
            elif pscl and scl and not psda and sda:    # STOP
                self.stops += 1
                active = False
            elif active and not pscl and scl:          # SCL rising: sample
                if nbits < 8:
                    bit = (bit << 1) | sda
                nbits += 1
            elif active and pscl and not scl:          # SCL falling
                if nbits == 8:
                    self.bytes.append(bit)
                    self.ack_low = True                # ACK during 9th clock
                elif nbits == 9:
                    self.ack_low = False
                    nbits, bit = 0, 0
            psda, pscl = sda, scl


@cocotb.test()
async def test_i2c_write(dut):
    """pico-examples i2c + pio_i2c.c command stream: START, 3 bytes, STOP."""
    host = await start(dut)
    prog = assemble(I2C)
    await host.load(prog.assembled)
    entry = prog.public_labels["entry_point"]

    SDA, SCL = 2, 3
    cfg = Config()
    cfg.apply_program(prog)
    cfg.clkdiv = 4
    cfg.out_base, cfg.out_count = SDA, 1
    cfg.set_base, cfg.set_count = SDA, 1
    cfg.side_base = SCL
    cfg.in_base = SDA                     # `wait 1 pin, 1` -> SCL = SDA + 1
    cfg.jmp_pin = SDA
    cfg.out_shiftdir = cfg.in_shiftdir = 0
    cfg.autopull, cfg.pull_thresh = 1, 16
    cfg.autopush, cfg.push_thresh = 1, 8
    await host.configure(cfg)

    slave = I2CSlave(dut, SDA, SCL)
    cocotb.start_soon(slave.run())

    # SDK init: pins low, pindirs 1, then invert OE -> both lines released
    await set_pins(host, cfg, SDA, 2, 0)
    await set_pindirs(host, cfg, SDA, 2, 0b11)
    cfg.oe_invert = 1
    await host.write_cfg(2, cfg.regs()[2])
    await host.exec(enc_jmp(entry))
    await host.ctrl(enable=1)

    def put16(v):
        return ((v & 0xFFFF) << 16) | (v & 0xFFFF)

    # set_scl_sda instructions (side-set = SCL pindir, set = SDA pindir; inverted OE)
    SC0_SD0 = 0xF780  # set pindirs, 0 side 0 [7]
    SC1_SD0 = 0xFF80  # set pindirs, 0 side 1 [7]
    SC1_SD1 = 0xFF81  # set pindirs, 1 side 1 [7]
    ICOUNT, FINAL, DATA, NAK = 10, 9, 1, 0

    async def put(word):
        while True:
            st, _ = await host.status()
            if not (st >> 5) & 1:            # TX FIFO not full
                break
        await host.push(put16(word))

    async def drain():
        while True:
            st, _ = await host.status()
            if (st >> 6) & 1:                # RX empty
                return
            await host.pop()

    payload = [0x50 << 1, 0x12, 0xC3]       # address 0x50 (write), 2 data bytes
    await put(1 << ICOUNT)                   # START: 2 instructions
    await put(SC1_SD0)
    await put(SC0_SD0)
    for i, b in enumerate(payload):
        last = i == len(payload) - 1
        await put((b << DATA) | (int(last) << FINAL) | (1 << NAK))
        await drain()
    await put(2 << ICOUNT)                   # STOP: 3 instructions
    await put(SC0_SD0)
    await put(SC1_SD0)
    await put(SC1_SD1)
    for _ in range(200):
        await ClockCycles(dut.clk, 100)
        if slave.stops:
            break
    await drain()
    dut._log.info(f"I2C slave saw starts={slave.starts} bytes={[hex(b) for b in slave.bytes]} stops={slave.stops}")
    assert slave.starts == 1 and slave.stops == 1
    assert slave.bytes == payload
    _, irq = await host.status()
    assert irq == 0, "unexpected NAK irq"


@cocotb.test()
async def test_crc16_snoop(dut):
    """ProtoEmu extension: CRC unit snoops UART TX bits; firmware-visible via MOV."""
    host = await start(dut)
    prog = assemble(UART_TX)
    await host.load(prog.assembled)
    cfg = Config()
    cfg.apply_program(prog)
    cfg.clkdiv = 2
    cfg.out_base, cfg.out_count = 0, 1
    cfg.crc_poly, cfg.crc_width, cfg.crc_src = 0x8005, 16, 1   # CRC-16/USB, snoop OUT
    await host.configure(cfg)
    await set_pins(host, cfg, 0, 1, 1)
    await set_pindirs(host, cfg, 0, 1, 1)
    await host.exec(enc_mov(3, 1, 3))        # mov crc, ~null  -> init 0xFFFF

    data = b"\x00\x01\x02\x03"
    await host.ctrl(enable=1)
    for c in data:
        await host.push(c)
    await ClockCycles(dut.clk, 2 * 8 * 11 * len(data) + 200)
    _, crc = await host.debug()

    # reference: CRC-16/USB (poly 0x8005, init 0xFFFF, refin/refout, xorout 0xFFFF)
    reg = 0xFFFF
    for byte in data:
        reg ^= byte
        for _ in range(8):
            reg = (reg >> 1) ^ 0xA001 if reg & 1 else reg >> 1
    usb = reg ^ 0xFFFF
    # hardware register is the MSB-first LFSR: USB CRC = ~bitrev16(hw)
    hw_as_usb = int(f"{crc:016b}"[::-1], 2) ^ 0xFFFF
    dut._log.info(f"CRC hw=0x{crc:04x} -> USB 0x{hw_as_usb:04x}, reference 0x{usb:04x}")
    assert hw_as_usb == usb


def crc16_usb(data):
    reg = 0xFFFF
    for byte in data:
        reg ^= byte
        for _ in range(8):
            reg = (reg >> 1) ^ 0xA001 if reg & 1 else reg >> 1
    return reg ^ 0xFFFF


@cocotb.test()
async def test_crc_frame_program(dut):
    """programs/crc_frame.pio: firmware sends 4 bytes, then pushes its CRC to the host."""
    host = await start(dut)
    prog = load_program_file("crc_frame.pio")
    await host.load(prog.assembled)
    cfg = Config()
    cfg.apply_program(prog)
    cfg.clkdiv = 2
    cfg.out_base, cfg.out_count = 0, 1
    cfg.crc_poly, cfg.crc_width, cfg.crc_src = 0x8005, 16, 1
    await host.configure(cfg)
    await set_pins(host, cfg, 0, 1, 1)
    await set_pindirs(host, cfg, 0, 1, 1)

    frame = b"USB!"
    cap = cocotb.start_soon(uart_capture(dut, 0, 16, len(frame)))
    await host.ctrl(enable=1)
    for c in frame:
        await host.push(c)
    got = await cap
    assert bytes(got) == frame
    await ClockCycles(dut.clk, 400)
    raw = (await host.pop()) & 0xFFFF
    as_usb = int(f"{raw:016b}"[::-1], 2) ^ 0xFFFF
    dut._log.info(f"frame {frame!r}: firmware CRC 0x{raw:04x} -> USB 0x{as_usb:04x}, reference 0x{crc16_usb(frame):04x}")
    assert as_usb == crc16_usb(frame)


@cocotb.test()
async def test_datasheet_sequence(dut):
    """The exact raw SPI byte sequence from docs/info.md 'How to test'."""
    host = await start(dut)
    for a, w in enumerate([0x9FA0, 0xF727, 0x6001, 0x0642]):
        await host.xfer([0x10, a, w >> 8, w & 0xFF])
    for cmd in ([0x20, 0x00, 0x0B], [0x22, 0x00, 0x10], [0x24, 0x00, 0x10],
                [0x25, 0x00, 0x20], [0x21, 0x03, 0x00],
                [0x24, 0x10, 0x10], [0x50, 0xE0, 0x01], [0x50, 0xE0, 0x81],
                [0x24, 0x00, 0x10]):
        await host.xfer(cmd)
    cap = cocotb.start_soon(uart_capture(dut, 0, 88, 2))
    await host.xfer([0x40, 0x01])
    for c in b"TT":
        await host.xfer([0x30, 0, 0, 0, c])
    assert bytes(await cap) == b"TT"
