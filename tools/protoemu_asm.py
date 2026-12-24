#!/usr/bin/env python3
"""ProtoEmu assembler.

Standard RP2040 PIO syntax (assembled by adafruit_pioasm) plus the ProtoEmu
extensions, which live in encodings the RP2040 marks reserved:

    mov crc, <src>        MOV destination 011 -> write CRC register
    mov <dst>, crc        MOV source 100      -> read CRC register
    mov crc, ~null        (invert op works as usual: init CRC to all ones)
    .word <value>         emit a raw 16-bit instruction word

Usage:
    python tools/protoemu_asm.py programs/uart_tx.pio
prints the instruction words and the configuration the program needs.
"""
import re
import sys

import adafruit_pioasm

_MOV_RE = re.compile(r"^(\s*mov\s+)([^,]+?)(\s*,\s*)(.+)$", re.IGNORECASE)


def _strip(line):
    return line.split(";", 1)[0].split("//", 1)[0].strip()


def _is_instruction(text):
    if not text or text.startswith("."):
        return False
    if text.endswith(":"):
        return False
    return True


class Program:
    """Same interface as adafruit_pioasm.Program: .assembled, .pio_kwargs,
    .public_labels."""

    def __init__(self, text):
        out_lines, patches = [], []
        index = 0
        for raw in text.splitlines():
            code = _strip(raw)
            line = raw
            if code.lower().startswith(".word"):
                value = int(code.split()[1], 0) & 0xFFFF
                patches.append((index, 0xFFFF, value))
                line = "    nop"
                code = "nop"
            elif _is_instruction(code):
                m = _MOV_RE.match(code)
                if m:
                    dst = m.group(2).strip()
                    rest = m.group(4)
                    src_tok = rest.split()[0]
                    if dst.lower() == "crc":
                        patches.append((index, 0x00E0, 0x0060))      # dest 011
                        dst = "y"
                    if src_tok.lstrip("~!:").lower() == "crc":
                        patches.append((index, 0x0007, 0x0004))      # src 100
                        rest = re.sub(r"crc", "null", rest, count=1, flags=re.IGNORECASE)
                    line = "    " + m.group(1).strip() + " " + dst + ", " + rest
            if _is_instruction(code):
                index += 1
            out_lines.append(line)
        prog = adafruit_pioasm.Program("\n".join(out_lines))
        words = list(prog.assembled)
        for i, mask, val in patches:
            words[i] = (words[i] & ~mask & 0xFFFF) | val
        self.assembled = words
        self.pio_kwargs = prog.pio_kwargs
        self.public_labels = getattr(prog, "public_labels", {})


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(1)
    prog = Program(open(sys.argv[1]).read())
    print("words:", " ".join(f"{w:04x}" for w in prog.assembled))
    for k, v in prog.pio_kwargs.items():
        print(f"{k}: {v}")
    if prog.public_labels:
        print("public labels:", prog.public_labels)


if __name__ == "__main__":
    main()
