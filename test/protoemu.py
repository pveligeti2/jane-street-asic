"""Host-side driver for the ProtoEmu chip, used by the cocotb tests.

Everything goes through the chip's real pins (SPI on ui_in[2:0]), exactly as a
microcontroller would drive the fabricated chip.
"""

import os
import sys

from cocotb.triggers import ClockCycles, RisingEdge

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools"))
import protoemu_asm  # noqa: E402  (PIO assembler + ProtoEmu CRC extensions)

PROGRAMS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "programs")

# command bytes (see src/host_cmd.v)
CMD_IMEM = 0x10
CMD_CFG = 0x20
CMD_TXF = 0x30
CMD_CTRL = 0x40
CMD_EXEC = 0x50
CMD_RXF = 0x60
CMD_STATUS = 0x70
CMD_IRQCLR = 0x80
CMD_DEBUG = 0x90

SCK_HALF = 8  # system clocks per SCK half-period (SCK = clk/16)


def assemble(src):
    return protoemu_asm.Program(src)


def load_program_file(name):
    with open(os.path.join(PROGRAMS, name)) as f:
        return protoemu_asm.Program(f.read())


class Config:
    """Mirror of the 8 configuration registers (see docs/microarch.md)."""

    def __init__(self):
        self.clkdiv = 1
        self.wrap_bottom, self.wrap_top = 0, 31
        self.jmp_pin = 0
        self.side_en = 0
        self.side_pindir = 0
        self.status_n, self.status_sel = 0, 0
        self.oe_invert = 0
        self.autopull = self.autopush = 0
        self.out_shiftdir = self.in_shiftdir = 1  # 1 = right
        self.pull_thresh = self.push_thresh = 0  # 0 = 32
        self.out_base, self.out_count = 0, 0
        self.set_base, self.set_count = 0, 0
        self.side_base, self.side_count = 0, 0  # side_count includes enable bit
        self.in_base = 0
        self.crc_poly, self.crc_width, self.crc_src = 0, 16, 0

    def apply_program(self, prog, origin=0):
        kw = prog.pio_kwargs
        pins = kw.get("sideset_pin_count", 0)
        en = 1 if kw.get("sideset_enable", False) else 0
        self.side_count = pins + en if pins else 0
        self.side_en = en
        self.side_pindir = 1 if kw.get("sideset_pindirs", False) else 0
        n = len(prog.assembled)
        self.wrap_bottom = origin + kw.get("wrap_target", 0)
        self.wrap_top = origin + kw.get("wrap", n - 1)

    def regs(self):
        return [
            self.clkdiv & 0xFFFF,
            (self.wrap_top << 8) | self.wrap_bottom,
            self.jmp_pin | (self.side_en << 4) | (self.side_pindir << 5)
            | (self.status_n << 8) | (self.status_sel << 11) | (self.oe_invert << 12),
            self.autopull | (self.autopush << 1) | (self.out_shiftdir << 2)
            | (self.in_shiftdir << 3) | ((self.pull_thresh & 31) << 4)
            | ((self.push_thresh & 31) << 9),
            self.out_base | (self.out_count << 4) | (self.set_base << 8) | (self.set_count << 12),
            self.side_base | (self.side_count << 4) | (self.in_base << 8),
            self.crc_poly & 0xFFFF,
            ((self.crc_width - 1) & 31) | (self.crc_src << 8),
        ]


class Host:
    def __init__(self, dut):
        self.dut = dut
        self.sck = 0
        self.cs = 1
        self.mosi = 0
        self.extra_in = 0  # ui_in[7:3]
        self._drive()

    def _drive(self):
        self.dut.ui_in.value = (self.extra_in << 3) | (self.mosi << 2) | (self.cs << 1) | self.sck

    def set_extra_inputs(self, v):
        self.extra_in = v & 0x1F
        self._drive()

    async def xfer(self, data):
        """One SPI transaction (CS low for the whole list). Returns MISO bytes."""
        clk = self.dut.clk
        self.cs, self.sck = 0, 0
        self._drive()
        await ClockCycles(clk, SCK_HALF)
        out = []
        for byte in data:
            rx = 0
            for i in range(7, -1, -1):
                self.mosi = (byte >> i) & 1
                self._drive()
                await ClockCycles(clk, SCK_HALF)
                self.sck = 1
                self._drive()
                rx = (rx << 1) | (int(self.dut.uo_out.value) & 1)
                await ClockCycles(clk, SCK_HALF)
                self.sck = 0
                self._drive()
            out.append(rx)
        await ClockCycles(clk, SCK_HALF)
        self.cs = 1
        self._drive()
        await ClockCycles(clk, SCK_HALF)
        return out

    # ---- high-level commands ----
    async def write_imem(self, addr, word):
        await self.xfer([CMD_IMEM, addr & 31, (word >> 8) & 0xFF, word & 0xFF])

    async def load(self, words, origin=0):
        for i, w in enumerate(words):
            await self.write_imem(origin + i, w)

    async def write_cfg(self, idx, val):
        await self.xfer([CMD_CFG | idx, (val >> 8) & 0xFF, val & 0xFF])

    async def configure(self, cfg):
        for i, v in enumerate(cfg.regs()):
            await self.write_cfg(i, v)

    async def push(self, word):
        await self.xfer([CMD_TXF] + list(word.to_bytes(4, "big")))

    async def pop(self):
        b = await self.xfer([CMD_RXF, 0, 0, 0, 0])
        return int.from_bytes(bytes(b[1:5]), "big")

    async def ctrl(self, enable=0, restart=0, clear=0):
        await self.xfer([CMD_CTRL, enable | (restart << 1) | (clear << 2)])

    async def exec(self, instr):
        await self.xfer([CMD_EXEC, (instr >> 8) & 0xFF, instr & 0xFF])

    async def status(self):
        b = await self.xfer([CMD_STATUS, 0, 0])
        return b[1], b[2]  # status byte, irq flags

    async def debug(self):
        b = await self.xfer([CMD_DEBUG, 0, 0, 0])
        return b[1] & 31, (b[2] << 8) | b[3]  # pc, crc

    async def clear_irq(self, mask):
        await self.xfer([CMD_IRQCLR, mask & 0xFF])


# ---- instruction encoders (for host EXEC) ----
def enc_set(dest, value):  # dest: 0 pins, 1 x, 2 y, 4 pindirs
    return 0xE000 | (dest << 5) | (value & 31)


def enc_jmp(addr):
    return 0x0000 | (addr & 31)


def enc_mov(dest, op, src):
    return 0xA000 | (dest << 5) | (op << 3) | src


async def reset_dut(dut):
    dut.ena.value = 1
    dut.ui_in.value = 0b010  # CS high
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 5)
    await RisingEdge(dut.clk)
