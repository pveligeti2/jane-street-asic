# Bug log

Every bug found, how it was found, and the fix. Keep adding to this — it is
evidence for the verification write-up ("what did each method catch?").

Context: the RTL was drafted with AI assistance (Claude) and is being verified
by Praneeth. Entries note which check caught each bug.

| # | Date | Found by | Symptom | Root cause | Fix |
|---|---|---|---|---|---|
| 1 | 2026-12-18 | Smoke test `test_i2c_write` (pico-examples I2C program vs bus model) | Slave never saw a byte; SM stuck at `irq wait 0 rel` (NAK path) | An instruction that writes pindirs (`set pindirs`) and side-sets pindirs in the same cycle: side-set was applied first, then overwritten by the instruction's write. RP2040 gives side-set priority. | `pio_sm.v`: apply side-set after the instruction's pin/pindir write, on top of the next-state value |
| 2 | 2026-12-18 | Smoke test `test_crc16_snoop` hung (simulation never advanced) | Icarus stuck in zero-delay loop once CRC snooping was enabled | CRC input bits were computed inside the same `always @(*)` block that consumed the CRC result, re-triggering itself every delta cycle (no real hardware loop, but a simulation livelock) | `pio_sm.v`: CRC inputs computed in their own combinational block from current state only |
| 3 | 2026-12-18 | `test_datasheet_sequence` (replays the raw bytes from `docs/info.md`) | Documentation gave wrong config bytes (`24 11 10`) | Doc error | Corrected to `24 10 10`; the test now guards the datasheet |
