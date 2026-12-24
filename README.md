![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# ProtoEmu — a programmable protocol emulator ASIC

Entry for the [Jane Street Protocol Emulator ASIC competition](https://blog.janestreet.com/protocol-emulator-asic-competition/)
(IHP 130 nm via Tiny Tapeout, 8x4 tiles).

**What it is:** a firmware-programmable I/O engine. One state machine runs
**unmodified Raspberry Pi RP2040 PIO programs** (UART, SPI, I2C from
pico-examples run as-is), plus a **hardware CRC snoop unit** — the piece PIO
lacks for CRC-protected protocols like USB, CAN and SD — reachable from firmware
through encodings the RP2040 leaves reserved. A host loads programs and data
over SPI.

| | |
|---|---|
| Architecture, registers, host commands | [docs/microarch.md](docs/microarch.md) |
| Instruction set | [docs/isa.md](docs/isa.md) |
| Datasheet / how to test | [docs/info.md](docs/info.md) |
| Example programs | [programs/](programs/) |
| Assembler (PIO + CRC extensions) | [tools/protoemu_asm.py](tools/protoemu_asm.py) |
| Tests | [test/](test/) — `cd test && make` |
| Verification plan and bug log | [docs/verification_plan.md](docs/verification_plan.md), [docs/bug_log.md](docs/bug_log.md) |

Praneeth Veligeti designed the architecture and specification. Claude assisted
with the RTL draft. Codex integrated the December 18 export with the Tiny
Tapeout template, added a local test runner and an exhaustive decoder check,
and ran both RTL checks. See the [verification plan](docs/verification_plan.md)
for results, commands and outstanding work.
