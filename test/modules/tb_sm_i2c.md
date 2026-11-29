# tb_sm_i2c.sv: I2C controller on one state machine

`tb_sm_i2c.sv` runs an I2C **controller** (master) on **one** `sm_no_smx_instr` (`DATA_WIDTH = 16`, the same as the top level). The state machine drives SDA (GPIO 4) and SCL (GPIO 5) **open-drain**. It talks to a behavioural I2C **target** at address `0x50` that has 256 bytes of memory, like an EEPROM. An independent bus monitor decodes the wires, and every test compares what it saw with the expected transaction.

Run it from `test/`:

```bash
make sim_tb_sm_i2c
```

It prints `SM I2C SystemVerilog test passed`. Otherwise it stops at the first failing check and names it, with the value it got and the value it expected. The waveform is written to `sim_outputs/modules/sv/sm_i2c.fst`.

Icarus prints a few `sorry: constant selects in always_* processes` notices for `sm_no_smx_instr.sv`. They are harmless.

---

## 1. Setup

```
 run(): host writes command words       run(): host reads one RX word per byte
    |                                        ^
    v                                        |
+---------+  tx_data, tx_empty, tx_level   +---------+
| TX FIFO | ----------+                    | RX FIFO |
| 4 deep  | <-------+ |                    | 4 deep  |
+---------+  tx_pop | |                    +---------+
                    | v                         ^ rx_data, rx_push
+---------+  instr +-------------------+        |
|  imem   | -----> |        dut        | -------+
| 64 x 16 | <----- |  sm_no_smx_instr  |
+---------+ mem_addr|  DATA_WIDTH = 16 |
                   +-------------------+
                     |  dirs_we/wdata  ^ gpio_in (SDA, SCL line levels)
                     v                 |
               +-------------+         |        pull-ups
               | gpio_out/oe |         |           |
               +-------------+         |    +------+------+
                     | pulls low       |    |             |
                     +-----------------+----+ SDA (GPIO 4)|
                     +-----------------+----+ SCL (GPIO 5)|
                                       |    |             |
                              +----------------+   +-------------+
                              | target model   |   | bus monitor |
                              | addr 0x50      |   | bus_log     |
                              | tmem[256]      |   +-------------+
                              +----------------+
```

| Item | Value | Why |
|---|---|---|
| `DATA_WIDTH` | 16 | The same as `pio_spi_top`. One 16-bit command word per I2C byte |
| SDA | GPIO 4 | `SET_BASE`, `OUT_BASE`, `IN_BASE` |
| SCL | GPIO 5 | `SIDESET_BASE`, `JMP_PIN`; also `IN_BASE + 1`, so `wait 1 pin 1` waits on SCL |
| Bit time | 16 SM cycles | SCL low 8, SCL high 8 |
| Clock divisor | `clkdiv` | Bit time in clocks = 16 × divisor |
| Target | address `0x50` | Register-pointer memory, optional clock stretching |

**Only 2 GPIOs, both bidirectional.** SDA is one pin (GPIO 4) and SCL is one pin (GPIO 5). The SM drives **and** reads each line on that same pin. There's no separate input pin and output pin per line, the way the UART uses a TX pin and an RX pin:

| Line | Pin | Driven by | Read by |
|---|---|---|---|
| SDA | GPIO 4 | `out pindirs, 1`, `set pindirs` (bit 0) | `in pins, 1` (`IN_BASE = 4`) |
| SCL | GPIO 5 | side-set (pindirs), `set pindirs` (bit 1) | `wait 1 pin 1` (`IN_BASE + 1`), `jmp pin` (`JMP_PIN = 5`) |

GPIO 4 and 5 are in the top level's bidirectional range (4–11), so they work with `pio_spi_top`'s GPIO controller. No input-only pin (0–3) or output-only pin (12–15) is used. On every cycle, the testbench checks that the SM writes and reads **only** GPIO 4 and 5 (`dir_err`, `read_err`).

### Memory and boot

`imem` holds the program at 0–31 and the config at 32–39 (CLKDIV, EXECCTRL, SHIFTCTRL, PINCTRL, low half first). After `rst` falls, the SM reads 32–39 into its config registers in 8 cycles, then starts at address 0.

| Config | Value |
|---|---|
| PINCTRL | `SIDESET_COUNT = 2` (enable + 1 bit), `SET_COUNT = 2`, `OUT_COUNT = 1`, `IN_BASE = 4`, `SIDESET_BASE = 5`, `SET_BASE = 4`, `OUT_BASE = 4` |
| EXECCTRL | `SIDE_EN = 1` (side-set is optional), `SIDE_PINDIR = 1` (side-set writes directions), `JMP_PIN = 5`, wrap 14 → 2 |
| SHIFTCTRL | OUT and IN shift **left** (I2C is MSB first), no autopull/autopush. The thresholds (16) are unused |

---

## 2. How the SM does I2C

### Open drain with only direction changes

An I2C line must never be driven high: a device pulls it low, and a pull-up resistor brings it high. So the program sets both output **levels** to 0 once (`set pins, 0`). After that it only changes the pin **directions**:

| Direction | Line |
|---|---|
| 1 (output) | pulled low |
| 0 (input) | released: high, unless the target pulls it low |

- **SCL** moves with side-set. `SIDE_PINDIR = 1` makes side-set write SCL's direction: `side 1` = SCL low, `side 0` = SCL released.
- **SDA** moves with `out pindirs, 1` in the bit loop.
- **START and STOP** use `set pindirs, n`. `SET_COUNT = 2`, so it writes SDA (bit 0) and SCL (bit 1) in one instruction. For example, `set pindirs, 1` means SDA low and SCL released.

The testbench checks on every cycle that the SM never drives a bus line high, and never drives any other pin.

### Why the word is inverted

Sending a 0 means pulling SDA low, which is direction **1**. Every bit is the opposite of the direction that sends it. So right after each `pull`, the program inverts the whole word with `mov osr, ~osr`, and every `out pindirs, 1` then writes the right direction. The control bits come out inverted too, so the program tests them with `jmp !x` ("jump if the bit was 1").

### Host command word (TX FIFO, one per byte)

```
 15     14 ............ 7     6      5      4 .. 0
+-------+----------------+-------+-------+--------+
| START |  DATA (MSB 14) |  ACK  | STOP  |   0    |
+-------+----------------+-------+-------+--------+
```

| Field | Meaning |
|---|---|
| START | Send a START before this byte. If the bus is mid-transaction (SCL low), it's a **repeated** START |
| DATA | The byte, MSB first. When reading, send `0xFF` (SDA released) so the target can drive it |
| ACK | The 9th bit the controller sends. Writing: 1 (release SDA so the target can ACK). Reading: 0 = ACK (more bytes please), 1 = NAK (last byte) |
| STOP | Send a STOP after this byte |

`cmd(start, data, ack, stop)` builds this word.

### RX word (RX FIFO, one per byte)

`[8:1]` holds the 8 bits that were on SDA, and `[0]` holds the 9th bit (0 = ACK, 1 = NAK). Reading, that's the target's data plus the controller's own ACK/NAK. Writing, it's an echo of the byte plus the **target's** ACK. Every byte returns exactly one RX word, so the host checks ACKs and gets read data the same way.

### Reads and writes are the same loop

All 9 bits of a byte go through the same loop: drive SDA, raise SCL, sample SDA, lower SCL. On a write the target only drives the 9th bit (its ACK). On a read it drives bits 1–8, and the controller drives the 9th. So one loop handles both directions, and a transfer is just a list of command words.

```
write 2 bytes to register 0x10 of device 0x50:
  cmd(1, 0xA0, 1, 0)   START, address 0x50 + W
  cmd(0, 0x10, 1, 0)   register pointer
  cmd(0, d0,   1, 0)
  cmd(0, d1,   1, 1)   last byte, then STOP

read 2 bytes from register 0x10:
  cmd(1, 0xA0, 1, 0)   START, address + W
  cmd(0, 0x10, 1, 0)   register pointer
  cmd(1, 0xA1, 1, 0)   repeated START, address + R
  cmd(0, 0xFF, 0, 0)   read, ACK
  cmd(0, 0xFF, 1, 1)   read, NAK, then STOP
```

### Blocking is fine here

UART had to be non-blocking, because a stall would freeze the other direction. I2C is **clocked by the controller**: if the SM stalls on `pull block` (TX FIFO empty) or `push block` (RX FIFO full), it holds SCL low, and the target simply waits. That's legal I2C. Tests 8 and 9 check it.

### Bit timing (16 cycles)

```
cycle:   0     4       8   9    10   12      16
SCL:  ___________/‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾\___ (next bit)
SDA:  ===X===========================
         ^ out pindirs (SDA changes mid-low)
                     ^ nop side 0: SCL released
                         ^ wait 1 pin 1: SCL really high? (clock stretch)
                              ^ in pins, 1: sample SDA mid-high
                                      ^ jmp y-- side 1: SCL low
```

SDA changes only while SCL is low, 4 cycles after SCL falls and 4 cycles before it rises. If the target stretches the clock by holding SCL low, `wait 1 pin 1` stalls until SCL really goes high, and the high half then starts from that point.

---

## 3. The program

27 instructions. "side 1" means SCL low and "side 0" means SCL released. `set pindirs, n` writes bit 0 to SDA and bit 1 to SCL, where 1 means pull low.

| Addr | Instruction | Hex | Part |
|---|---|---|---|
| 0 | `set pins, 0` | E000 | **Init**: SDA, SCL output levels 0 |
| 1 | `set pindirs, 0` | E080 | Release both: bus idle |
| 2 | `pull block` | 80A0 | **Entry** (wrap bottom): next command word |
| 3 | `mov osr, ~osr` | A0EF | Invert it (open drain) |
| 4 | `out x, 1` | 6021 | X = ~START |
| 5 | `jmp !x 20` | 0034 | START requested: go to start |
| 6 | `set y, 8` | E048 | **Byte**: 9 bits |
| 7 | `out pindirs, 1 side 1 [3]` | 7B81 | **Bit loop**: SDA, SCL low |
| 8 | `nop side 0 [1]` | B142 | Release SCL |
| 9 | `wait 1 pin 1 [1]` | 21A1 | Wait until SCL is high (stretching) |
| 10 | `in pins, 1 [3]` | 4301 | Sample SDA |
| 11 | `jmp y-- 7 side 1 [3]` | 1B87 | SCL low; next bit |
| 12 | `push block` | 8020 | Byte + ACK to the RX FIFO |
| 13 | `out x, 1` | 6021 | X = ~STOP |
| 14 | `jmp !x 15` | 002F | STOP requested: go to stop. Otherwise wrap to 2 (wrap top) |
| 15 | `set pindirs, 3 [3]` | E383 | **Stop**: SDA low, SCL low |
| 16 | `set pindirs, 1 [3]` | E381 | Release SCL |
| 17 | `wait 1 pin 1 [3]` | 23A1 | SCL high |
| 18 | `set pindirs, 0 [7]` | E780 | Release SDA while SCL high: **STOP**. Then bus-free time |
| 19 | `jmp 2` | 0002 | Next command |
| 20 | `jmp pin 23` | 00D7 | **Start**: SCL high (bus idle)? skip ahead |
| 21 | `set pindirs, 2 [3]` | E382 | SCL low (repeated START): release SDA first... |
| 22 | `set pindirs, 0 [3]` | E380 | ...then release SCL |
| 23 | `wait 1 pin 1 [3]` | 23A1 | SCL high |
| 24 | `set pindirs, 1 [3]` | E381 | SDA low while SCL high: **START** |
| 25 | `set pindirs, 3 [3]` | E383 | SCL low |
| 26 | `jmp 6` | 0006 | Send the byte |

`nop` is `mov y, y`, which doesn't touch Y, the bit counter.

### Init (0–1)

- `set pins, 0` (address 0) sets the output **values** of SDA and SCL to 0. It doesn't release anything, and on its own it doesn't change the bus: the pins are still inputs (direction 0 from reset), so the value isn't driven yet. It only decides what the pin will drive **whenever** its direction is later set to output, which is always 0 (low).
- `set pindirs, 0` (address 1) is the instruction that **releases** the lines: it sets both directions to input, so the pull-ups hold the bus high (idle).

From here on, only directions change.

### Entry (2–5)

- `pull block` waits for the host's next command word. While it waits, the bus stays exactly as it is.
- `mov osr, ~osr` inverts the word (section 2).
- `out x, 1` takes the START bit (inverted). `jmp !x` goes to the start sequence if it was 1.

### Byte (6–12)

`set y, 8` sets up 9 passes, because `jmp y--` jumps while Y is nonzero before it decrements. Each pass is one bit:

- `out pindirs, 1 side 1 [3]`: SDA takes the next bit. SCL is low (it already is, so `side 1` just keeps it there).
- `nop side 0 [1]`: release SCL.
- `wait 1 pin 1 [1]`: don't go on until SCL has really gone high. A target that is busy holds SCL low (clock stretching), and this waits for it.
- `in pins, 1 [3]`: sample SDA into the ISR, in the middle of SCL high.
- `jmp y-- 7 side 1 [3]`: pull SCL low, then the next bit.

After 9 bits the ISR holds `{byte, ack}`, and `push block` sends it to the RX FIFO.

### After the byte (13–14)

`out x, 1` takes the STOP bit, and `jmp !x 15` goes to the stop sequence if it was 1. Otherwise address 14 is the wrap top, so execution goes back to `pull` at 2 at no cost. SCL stays low between bytes. That's normal I2C: the bus waits for the controller.

### Stop (15–19)

SCL is low here. SDA goes low first, then SCL is released (and the program waits for it to really go high), then SDA is released. SDA rising while SCL is high is the STOP. `[7]` adds bus-free time before the next START.

### Start (20–26)

`jmp pin 23` tests SCL (`JMP_PIN = 5`):

- **SCL high**: the bus is idle, and both lines are already released. Go straight to 23.
- **SCL low**: we're mid-transaction, so this is a **repeated** START. First release SDA (while SCL is low, so that isn't a STOP), then release SCL.

Then SDA goes low while SCL is high, which is the START, and SCL goes low, ready for the first bit.

### Full memory image (hex)

These are the 40 words the testbench loads into `imem` at clock divisor 1. The format is `$readmemh`: one word per line from address 0, and `//` comments are ignored.

```
// ---- program (0-31) ----
E000  // 0   set pins, 0
E080  // 1   set pindirs, 0
80A0  // 2   pull block                 (entry, wrap bottom)
A0EF  // 3   mov osr, ~osr
6021  // 4   out x, 1
0034  // 5   jmp !x 20
E048  // 6   set y, 8                   (byte)
7B81  // 7   out pindirs, 1 side 1 [3]  (bit loop)
B142  // 8   nop side 0 [1]
21A1  // 9   wait 1 pin 1 [1]
4301  // 10  in pins, 1 [3]
1B87  // 11  jmp y-- 7 side 1 [3]
8020  // 12  push block
6021  // 13  out x, 1
002F  // 14  jmp !x 15                  (wrap top)
E383  // 15  set pindirs, 3 [3]         (stop)
E381  // 16  set pindirs, 1 [3]
23A1  // 17  wait 1 pin 1 [3]
E780  // 18  set pindirs, 0 [7]
0002  // 19  jmp 2
00D7  // 20  jmp pin 23                 (start)
E382  // 21  set pindirs, 2 [3]
E380  // 22  set pindirs, 0 [3]
23A1  // 23  wait 1 pin 1 [3]
E381  // 24  set pindirs, 1 [3]
E383  // 25  set pindirs, 3 [3]
0006  // 26  jmp 6
001B  // 27  jmp 27                     (unused, never reached)
001C  // 28  jmp 28                     (unused, never reached)
001D  // 29  jmp 29                     (unused, never reached)
001E  // 30  jmp 30                     (unused, never reached)
001F  // 31  jmp 31                     (unused, never reached)
// ---- config (32-39), loaded at boot ----
0000  // 32  CLKDIV[15:0]     FRAC = 0
0001  // 33  CLKDIV[31:16]    INT = 1
E100  // 34  EXECCTRL[15:0]   WRAP_TOP = 14, WRAP_BOTTOM = 2
6500  // 35  EXECCTRL[31:16]  SIDE_EN = 1, SIDE_PINDIR = 1, JMP_PIN = 5
0000  // 36  SHIFTCTRL[15:0]
2100  // 37  SHIFTCTRL[31:16] PULL_THRESH = 16, PUSH_THRESH = 16, OUT/IN shift left
1484  // 38  PINCTRL[15:0]    IN_BASE = 4, SIDESET_BASE = 5, SET_BASE = 4, OUT_BASE = 4
4812  // 39  PINCTRL[31:16]   SIDESET_COUNT = 2, SET_COUNT = 2, OUT_COUNT = 1
```

Only addresses 32 and 33 change with the clock divisor:

| Divisor | 32 (`CLKDIV[15:0]`) | 33 (`CLKDIV[31:16]`) |
|---|---|---|
| 1 | 0000 | 0001 |
| 2 | 0000 | 0002 |
| 3 | 0000 | 0003 |
| 2.5 | 8000 | 0002 |

---

## 4. Testbench pieces

### Models

| Model | What it does |
|---|---|
| `imem` | 64 × 16 instruction memory with a synchronous read, like the IHP SRAM |
| TX FIFO | 4 deep, first-word fall-through, written by `run()` |
| RX FIFO | 4 deep, read by `run()` |
| `gpio_out` / `gpio_oe` | Pin levels and directions, updated from the SM's write masks |
| Bus (`sda`, `scl`) | Open drain: a line is low if the SM pulls it low (`oe = 1`, `out = 0`) or the target does. Otherwise it's high (pull-up) |
| Target | I2C device at `0x50`. On a write, the first data byte sets the pointer and later bytes are stored at `tmem[ptr++]`. On a read, it sends `tmem[ptr++]` until the controller NAKs. It ACKs its own address and every written byte, and ignores other addresses. With `stretch > 0`, it holds SCL low for that many cycles after every SCL fall while it's addressed. It samples the wires on the clock, like a real device |
| Bus monitor | An independent decoder of the wires, separate from the target. It logs every START, STOP and byte+ACK into `bus_log`. It also counts SCL pulses outside a transaction (`stray_clk`) and wrong SCL periods inside a byte (`period_err`) |
| `od_err`, `dir_err`, `read_err` | Count cycles where the SM drives a bus line **high**, writes any pin other than SDA/SCL, or reads (`pins_re`) any pin other than SDA/SCL. All must stay 0 |

### Bus log entries

| Entry | Meaning |
|---|---|
| `EV_START \| n` | SDA fell while SCL was high. `n` is the SCL rises since the last complete byte: 0 for a first START, 1 for a repeated START (SCL had to rise once to get high again) |
| `EV_STOP \| 1` | SDA rose while SCL was high, after its own SCL rise |
| `EV_BYTE \| {byte, ack}` | 9 SCL rises: the 8 data bits and the ACK bit |

If the SM ever moved SDA while SCL was high in the middle of a byte, the monitor would log a false START/STOP, or a START with a partial bit count, and the log comparison would fail.

### Helpers

| Task / function | What it does |
|---|---|
| `prog(a)` / `prog_hex(a)` | The program built with encoders, and the same program hand-assembled |
| `cmd(start, data, ack, stop)` | The host's 16-bit command word |
| `reset_all(div, stretch)` | Reset, load the program and config, boot. `div` is 16.8 fixed point (`24'h0100` = 1, `24'h0280` = 2.5). Sets the target's clock stretch. The SM is left disabled |
| `xfer_write(addr, reg, n)` | Adds the command words for "write `wbuf[0..n-1]` to `reg`", and the expected bus log |
| `xfer_read(addr, reg, n)` | Adds the command words for "read `n` bytes from `reg`" (a repeated START; ACK all but the last, NAK the last), and the expected log with `wbuf` as the expected data |
| `run(what)` | Writes all the command words (waiting while the TX FIFO is full) and, at the same time, reads one RX word per command. Optional pause before one TX word (`tx_gap_at`, `tx_gap_len`), and a late reader start (`rx_delay`). Then waits for the bus to go idle |
| `check_bus(what)` | Checks that `bus_log` equals the expected log, every RX word equals the matching byte on the bus, and the pin and timing counters are all 0 |
| `check(got, exp, what)` | Stops with `$fatal` if `got != exp` |

---

## 5. The tests

10 tests, run 17 times in total ([tb_sm_i2c.sv:945](tb_sm_i2c.sv)):

| Test | Runs |
|---|---|
| 1. Program | once |
| 2. Idle | once |
| 3. Write | 1 byte and 4 bytes at divisor 1; 3 bytes at divisor 3 |
| 4. Read | 1 byte and 5 bytes at divisor 1; 2 bytes at divisor 3 |
| 5. Write then read back | divisors 1 and 2.5 |
| 6. Address NAK | once |
| 7. Clock stretching | 5 and 40 cycles |
| 8. TX FIFO underrun | once |
| 9. RX FIFO full | once |
| 10. Bit timing | divisors 1 and 2 |

Every test that makes a transfer ends with `check_bus`. So each one also checks the whole bus log, every RX word, the open-drain rule, the pins used, stray clocks, and the SCL period inside each byte (at an integer divisor with no stretching).

| Test | What it covers | Bug it would catch |
|---|---|---|
| 1. Program | Encoders match the hand-assembled hex; command word layout | A wrong encoder or field position |
| 2. Idle | After init: bus high, no pin driven, levels 0, SM stalled on `pull`, no events | SM leaves a line pulled low, drives a level of 1, or runs without a command |
| 3. Write | START, address, pointer, data, STOP on the wires; the target ACKs every byte; target memory updated; neighbouring bytes untouched | Wrong bit order, shift direction, START/STOP sequence, ACK slot, or bit count |
| 4. Read | Repeated START, target data on SDA, controller ACK then NAK, STOP | Controller not releasing SDA when reading, wrong ACK/NAK, repeated START that looks like a STOP |
| 5. Write then read back | Two transactions back to back, including a fractional divisor | Bus not returned to idle between transactions; timing broken by an uneven clock |
| 6. Address NAK | A START + byte + STOP in one word, the host sees NAK, then the bus works again | A missing NAK reported to the host; a bus stuck after a NAK |
| 7. Clock stretching | The target holds SCL low for 5 or 40 cycles after every fall; data is still correct | Controller not waiting for SCL high (`wait 1 pin 1` broken), so it samples too early |
| 8. TX FIFO underrun | The host pauses mid-transaction. The SM waits at `pull` with SCL low and SDA steady, nothing on the bus, then carries on | A stall that changes the bus, or a lost byte |
| 9. RX FIFO full | The host doesn't read. After 4 bytes the SM waits at `push` with SCL low, then finishes when the host reads. Nothing is lost | `push block` not stalling (bytes dropped), or a bus glitch while stalled |
| 10. Bit timing | SCL high exactly 8 × div clocks; SDA stable at least 4 × div clocks before SCL rises | Wrong delays, SDA changing too close to the SCL edge |

### 1. Program (`test_program`)

Code: `tb_sm_i2c.sv` line 708.

Checks that `prog()` builds exactly the hand-assembled words in `prog_hex()`, and that `cmd()` puts START, DATA, ACK and STOP at bits 15, 14:7, 6 and 5.

### 2. Idle (`test_idle`)

Code: line 717.

```systemverilog
reset_all(24'h0100, 0);
en = 1;
step(200);
check(sda && scl, 1);           // bus idles high
check(gpio_oe, 0);              // nothing pulled low
check(gpio_out & BUS, 0);       // output levels are 0 (open drain)
check(pc, 2); check(dut.stall, 1);   // waiting at "pull block"
check(bus_log.size(), 0);       // no bus activity
```

### 3. Write (`test_write`)

Code: line 731.

```
 run(): cmd words --> TX FIFO --> dut --SDA/SCL--> target: tmem[0x10..] = data
                                   |                 |
                                   v                 +--> bus monitor: bus_log
                                RX FIFO --> run(): {byte, ack} per byte
```

```systemverilog
reset_all(div << 8, 0);
xfer_write(0x50, 0x10, n);      // START A0, 10, data..., STOP
run(what);
check_bus(what);                // exact bus log; RX words = bytes + target ACK (0)
check(tmem[0x10 + i], pattern[i]);   // data landed
check(tmem[0x10 + n], 0x10 + n);     // next byte untouched
```

### 4. Read (`test_read`)

Code: line 749.

```systemverilog
fill_tmem(0x5A);                // tmem[i] = i ^ 0x5A
xfer_read(0x50, 0x20, n);       // START A0, 20, Sr A1, FF x n (ACK..., NAK), STOP
run(what);
check_bus(what);                // RX word i = {tmem[0x20 + i], ack}; repeated START logged as EV_START | 1
check(tstate, T_IDLE);          // target saw the STOP
```

### 5. Write then read back (`test_write_read`)

Code: line 764. It writes 6 bytes to `0x80`, then reads them back in a second transaction. At divisor 2.5 the SM ticks every 2 or 3 clocks, so the period check is turned off, but the bus log and data must still match exactly.

### 6. Address NAK (`test_addr_nak`)

Code: line 782.

```systemverilog
add(1, {7'h23, 1'b0}, 1, 1);    // START, address 0x23 (nobody), STOP, all in one word
run(what);
check_bus(what);                // log: START, byte 0x46 with ACK bit 1, STOP
check(rxw[0][0], 1);            // host sees NAK
xfer_write(0x50, 0x05, 1);      // then a normal write works
run(what); check_bus(...); check(tmem[5], 0xE7);
```

### 7. Clock stretching (`test_stretch`, 5 and 40 cycles)

Code: line 806. The target holds SCL low for `st` cycles after every SCL fall. A 3-byte write and a 3-byte read must give exactly the same bus log and data as without stretching. `scl_low_max >= st` shows the stretch really happened.

### 8. TX FIFO underrun (`test_tx_underrun`)

Code: line 826. The host pauses for 1200 cycles before the 4th command word. That leaves the SM with nothing to `pull` in the middle of a transaction.

```systemverilog
fork
    run(what);                  // pause before word 3
    begin
        wait for START + 3 bytes in bus_log; step(100);
        check(pc, 2);           // SM waits at pull
        check(scl, 0);          // holding SCL low
        step(200);
        check(bus_log.size(), 4);   // nothing new on the bus
        check(sda, sda0);           // SDA didn't move
    end
join
check_bus(what);                // the whole transaction is still correct
```

### 9. RX FIFO full (`test_rx_full`)

Code: line 865. The reader starts 2000 cycles late, during an 8-byte write.

```systemverilog
fork
    run(what);                  // rx_delay = 2000
    begin
        step(1500);
        check(rx_cnt, 4);       // RX FIFO full
        check(pc, 12); check(dut.stall, 1);  // waiting at "push block"
        check(scl, 0);          // holding SCL low
        check(bus_log.size(), 6);   // START + 5 bytes; the 5th is waiting to be pushed
    end
join
check_bus(what);                // every RX word arrived, in order
```

### 10. Bit timing (`test_timing`, divisors 1 and 2)

Code: line 896. A watcher runs during a 2-byte write until the STOP. For every SCL pulse after the START, it checks that SCL is high for exactly `8 × div` clocks, and that SDA last changed at least `4 × div` clocks before SCL rose.

---

## 6. Does it catch bugs?

Each of these bugs was put into a scratch copy of the SM (`sm_no_smx_instr.sv`, or `decode.sv` for side-set enable). The test failed every time:

| Bug | Caught by |
|---|---|
| `SIDE_PINDIR` ignored (side-set writes levels, not directions) | Write: no RX word, because SCL never moves |
| `wait pin` uses the absolute GPIO, not `IN_BASE`-relative | Write: no RX word, because it waits on GPIO 1 forever |
| `mov ~` (invert) ignored | Write: the bus never goes idle |
| `push block` never stalls | RX full: the SM didn't wait at `push` |
| `pull block` never stalls | Idle: the bus isn't high |
| `jmp pin` reads GPIO 0 instead of `JMP_PIN` | Write: the first START is logged as a repeated START |
| `set` writes only 1 pin (ignores `SET_COUNT = 2`) | Write: the bus never goes idle |
| `SIDE_EN` ignored (every instruction side-sets) | Write: an extra event in the bus log |

---

## 7. Things to look at in the waveform

Open `sim_outputs/modules/sv/sm_i2c.fst` and add:

- `tb_sm_i2c.sda`, `tb_sm_i2c.scl`: the two wires.
- `tb_sm_i2c.dut.pc`: entry (2–5), byte (6–12), stop (15–19), start (20–26).
- `tb_sm_i2c.gpio_oe`: bits 4 and 5 are the SM pulling SDA and SCL low.
- `tb_sm_i2c.t_sda_low`, `tb_sm_i2c.t_scl_low`: the target pulling SDA low (ACK, read data) and SCL low (stretching).
- `tb_sm_i2c.dut.osr_q`, `tb_sm_i2c.dut.isr_q`, `tb_sm_i2c.dut.y`: the inverted command word shifting out, bits arriving, and the bit counter.
- `tb_sm_i2c.tx_pop`, `tb_sm_i2c.rx_push`, `tb_sm_i2c.tstate`.

---

## 8. Limits of this design

- **Controller only.** The SM is always the master, and there is no multi-controller arbitration. A second controller pulling SDA low while we send a 1 isn't detected, though it does show up in the RX echo.
- **The host checks ACKs.** A NAK doesn't stop the SM by itself. The host sees bit 0 = 1 in the RX word and should end the transfer, for example with a STOP on the next word.
- **A START needs a byte.** START and STOP ride on a byte's command word. There's no "STOP only" word.
- **Fixed speed.** One bit is 16 SM cycles, so the clock divisor sets the I2C rate: bit rate = clk / (16 × divisor). For 100 kHz from a 50 MHz clock, the divisor is 31.25.
- **Clock stretching** is supported on every bit, including a STOP or repeated START (`wait 1 pin 1` at 17 and 23).

---

## 9. Adding a test

1. Write a `task automatic test_<name>()` that starts with `reset_all(div, stretch)`, fills `tmem`, and sets `en = 1`.
2. Build the transfer with `xfer_write` / `xfer_read`, or `add()` plus `e_start` / `e_rstart` / `e_byte` / `e_stop` for anything unusual.
3. Call `run(what)`, then `check_bus(what)`, then check `tmem` or the RX words.
4. Call it from the `initial` block before the "passed" message.
