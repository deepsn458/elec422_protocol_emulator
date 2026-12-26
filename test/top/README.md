# Top-level tests

Each testbench here puts the **SPI host model** (`src/integration/spi_master.sv`) in front of the **chip top level** (`src/pio_spi_top.sv`). The host drives the chip only through SPI frames, the way a real controller would. Each frame is full duplex: before `loaded`, the 40 frames of the program image fill the instruction memory; after it, every frame pushes its word into the TX FIFO and returns the oldest RX FIFO word, or 0 if the RX FIFO is empty.

```
spi_master ──sclk, cs_n, mosi──► pio_spi_top ──pad_out, pad_oe──► pad model (UART line / I2C bus + target / SPI peripheral)
           ◄──────miso──────────             ◄──pad_in───────────
```

| Target | Testbench | Adapted from | What it runs |
|---|---|---|---|
| `make sim_top_uart` | [tb_uart.sv](tb_uart.sv) | `test/modules/tb_sm_uart.sv` | Full-duplex UART: TX on GPIO 6, RX on GPIO 2 |
| `make sim_top_i2c` | [tb_i2c.sv](tb_i2c.sv) | `test/modules/tb_sm_i2c.sv` | Open-drain I2C controller: SDA GPIO 4, SCL GPIO 5, target at 0x50 |
| `make sim_top_usb_ls_host` | [tb_usb_ls_host.sv](tb_usb_ls_host.sv) | - | Low-speed USB host: D+ GPIO 4, D- GPIO 5, device model with clock error. See [usb_ls_host.md](usb_ls_host.md) |
| `make sim_top_spi` | [tb_spi.sv](tb_spi.sv) | `test/modules/tb_sm_spi.sv` | SPI controller, mode 0, 8 bits: MISO GPIO 4, MOSI 5, SCK 6, CS_N 7, `spi_slave` as the peripheral |

Run them from `test/` (inside the dev container). Waveforms go to `sim_outputs/top/sv/<name>.fst`. [top_tb_common.svh](top_tb_common.svh) holds the shared host helpers: `spi_xfer` (one frame), `spi_reset`, `load_hex`, `check_config` and `spi_load` (40 frames, then checks `loaded`, the instruction memory and an empty TX FIFO).

### Programs (.hex)

Each test loads its program from a `.hex` file at run time, the same way `test/modules/tb_sm_spi.sv` does:

```
assembly/<name>.pio ──pio_assembler.py──► programs/<name>.hex ──+HEX=──► tb_<name>.sv ──40 SPI frames──► chip
```

- [assembly/](assembly/) holds the sources and [programs/](programs/) the assembled images (40 words in `$readmemh` format: 32 program slots, then CLKDIV, EXECCTRL, SHIFTCTRL and PINCTRL, low half first). Both are checked in.
- `make sim_top_<name>` passes `+HEX=test/top/programs/<name>.hex`. To try another image, run the `.vvp` by hand with a different `+HEX=`.
- `load_hex` replaces only CLKDIV, so each test can sweep the clock divisor. Everything else is sent as assembled.
- `test_program` checks the image against an independent hand encoding of the same program in the testbench (built with `test/integration/sm_tb_common.svh`), and checks the config words against the pin map and shift settings the testbench's models assume. A changed `.pio` that no longer matches the testbench fails there, before any traffic.

After editing a `.pio`, regenerate its image from the repository root:

```sh
python3 src/assembler/pio_assembler.py test/top/assembly/uart.pio -o test/top/programs/uart.hex
python3 src/assembler/pio_assembler.py test/top/assembly/i2c.pio  -o test/top/programs/i2c.hex
python3 src/assembler/pio_assembler.py test/top/assembly/spi.pio  -o test/top/programs/spi.hex
python3 src/assembler/pio_assembler.py test/top/assembly/usb_ls_host.pio -o test/top/programs/usb_ls_host.hex
```

**Known assembler gap:** the assembler emits a NOP for `irq` (it treats IRQ as reserved; see the XFAIL rows of `test/integration/assembler_test.py`). The UART program's `irq 4 rel` (slot 26, framing error) is therefore `A042` in `uart.hex`, not `C014`. `tb_uart` accepts either word, prints a NOTE, and then expects the framing-error flag to stay 0. Everything else in the framing test (nothing pushed, TX keeps running, RX recovers) is still checked. Once the assembler encodes `irq`, regenerate `uart.hex`, and the flag checks turn back on.

## What changes at the top level

The module tests feed the SM's FIFOs directly. Through SPI, four things are different, and both programs and hosts were adapted for them:

1. **Every frame writes the TX FIFO.** There is no read-only frame, so reading costs a TX word. Each program has a word that does nothing:
   - UART: `16'hFFFF` is 16 high samples, an idle line.
   - I2C: command words gained a VALID bit ([15]); `16'h0000` is pulled and skipped (`out x, 1` + `jmp x-- entry`, 2 extra instructions).
   - SPI: same idea. A TX word is `{1'b1, byte, 7'b0}`, and `16'h0000` is pulled and skipped with no chip select (`out x, 1` + `jmp !x`, 2 extra instructions; no inversion here, unlike I2C).
2. **An empty RX FIFO reads as 0**, which a real result could also be (UART byte 0x00; I2C byte 0x00 with ACK). Both programs load `ISR` with all ones (`mov isr, ~null`) before each received byte, so a result is never 0:
   - UART RX word = `{byte, 8'hFF}`.
   - I2C RX word = `{7'h7F, byte, ack}`.
   - SPI RX word = `{8'hFF, byte}` (`mov isr, ~null` replaces `mov isr, null`, so the bus timing doesn't change).
3. **The host can't see FIFO levels**, so it paces itself:
   - UART: the host streams at the line rate, one frame per TX word time (64 SM cycles = `64 * div` clocks), after two back-to-back priming frames. TX words are consumed as fast as they arrive, and both 16-bit halves of a byte (30 one-third-bit samples + 2 padding bits) are always queued back to back. An SPI frame takes about 142 clocks (`CLK_DIV = 4`), so the **clock divisor must be ≥ 2.5**. The priming frame is safety margin: in bug-injection runs, a strictly periodic stream without it still passed.
   - I2C: one command in flight. The host sends a command, polls with no-ops until its RX word arrives, then sends the next. The SM waits at `pull` with SCL low between bytes, which is legal I2C.
   - SPI: at most `win` bytes in flight (1, or 4 in the loopback test), polling with no-ops. CS_N rises between bytes anyway, so pauses between bytes are harmless.
4. **The host can't clear IRQ flags** (`pio_spi_top` has no input for it), so the UART framing-error flag stays set until `rst`.

The UART and I2C programs are 30 words (the module versions are 29 and 27); the SPI program is 13 (the module version is 11).

## Program vs. TX words

The same SPI frames carry two different things, depending on `loaded`:

```
 after reset
     │
     ▼
 ┌───────────── load: frames 1–40 (imem_we = rx_valid & ~loaded) ─────────────┐
 │  words 0–31  = the program (PIO instructions)  ──► instruction SRAM         │
 │  words 32–39 = config (CLKDIV, EXECCTRL, ...)  ──► instruction SRAM         │
 └─────────────────────────────────────────────────────────────────────────────┘
     │  `loaded` goes high, and the SM boots and runs the program
     ▼
 ┌───────────── run: frame 41 onward (tx_we = rx_valid & loaded) ─────────────┐
 │  every word  ──► TX FIFO  ──► pulled and acted on by the program            │
 └─────────────────────────────────────────────────────────────────────────────┘
```

The program says *how* to speak the protocol and doesn't change after the load. The TX words say *what* to send right now. The PIO hardware doesn't define what a TX word means: each program sets its own format and takes the word apart with `out`.

- **UART:** a TX word is 16 raw samples of the TX line (3 per bit), and the program copies them onto the pin. The host builds the start bit, the data bits and the stop bit itself, so `16'hFFFF` is simply an idle line.
- **I2C:** a TX word is a command, one bus byte plus what to do around it.

## Word formats

What each program expects in a TX word and returns in an RX word:

| | TX word (host → chip) | No-op TX word | RX word (chip → host) |
|---|---|---|---|
| UART | 16 line samples, LSB first. A byte is 2 words, low half first: start, 8 data bits LSB first, stop, each 3 times, then 2 padding 1s | `16'hFFFF` (idle line) | `{byte, 8'hFF}` |
| I2C | `{VALID, START, byte, ACK, STOP, 4'b0}`, MSB first | `16'h0000` (VALID = 0) | `{7'h7F, byte, ack}` |
| SPI | `{VALID, byte, 7'b0}`, MSB first | `16'h0000` (VALID = 0) | `{8'hFF, byte}` |

The no-op word exists because every frame writes the TX FIFO. The RX marker bits (the `F`s) exist because an empty RX FIFO reads as 0. Both are covered under [Gaps in the design](#gaps-in-the-design).

### The I2C command word

```
 bit:   15     14     13..6    5     4     3..0
      VALID  START   DATA     ACK   STOP   0000
```

| Field | Meaning |
|---|---|
| VALID | 1 = command; 0 = no-op, pulled and skipped |
| START | Make a START (or a repeated START) before the byte |
| DATA | The byte for SDA, MSB first. Use `8'hFF` (released) to read a byte from the target |
| ACK | The 9th bit on SDA. When writing, 1 releases SDA so the target can ACK. When reading, the controller sends 0 = ACK or 1 = NAK |
| STOP | Make a STOP after the byte |
| 3..0 | Unused. The fields take 12 of the 16 bits, and the word shifts out MSB first |

The command format comes from `test/modules/tb_sm_i2c.sv`; the top-level test only adds VALID.

**Why it isn't just the data byte.** An I2C transaction has bus events that aren't bytes, and only the host knows where they go. Reading register 0x05 of the target at 0x50 takes 4 words:

```
 START │ 0xA0 │ ack │ 0x05 │ ack │ START │ 0xA1 │ ack │ 0x3C │ NAK │ STOP
       │ addr + W   │ register   │ (repeated)  addr + R  │ from target
       └─ word 1 ───┴─ word 2 ───┴──────── word 3 ───────┴─ word 4 ────────┘
```

| Word | VALID | START | DATA | ACK | STOP |
|---|---|---|---|---|---|
| 1: address + write | 1 | 1 | `A0` | 1 (released) | 0 |
| 2: register number | 1 | 0 | `05` | 1 (released) | 0 |
| 3: address + read | 1 | 1 (repeated) | `A1` | 1 (released) | 0 |
| 4: read a byte | 1 | 0 | `FF` (released) | 1 = NAK, last byte | 1 |

**The program only shifts bits out.** It doesn't decode or compute anything. DATA and ACK go onto SDA, and each control bit picks a branch (`out x, 1` plus a `jmp`):

```
 pull                             take one word from the TX FIFO
 mov osr, ~osr                    invert it (open drain: pindir 1 = pull SDA low)
 out x,1 ; jmp x-- entry          VALID: 0 → back to pull (no-op)
 out x,1 ; jmp !x start           START: 1 → START sequence first
 ┌► out pindirs,1   side SCL low  next bit onto SDA
 │  nop             side SCL high
 │  wait 1 pin SCL                wait while the target stretches SCL
 │  in pins,1                     sample SDA (read data / ACK)
 └─ jmp y--         side SCL low  9 times: D7..D0, then ACK
 push                             result {7'h7F, byte, ack} to the RX FIFO
 out x,1 ; jmp !x stop            STOP: 1 → STOP sequence
 (wrap back to pull)
```

- ACK is just the 9th bit of the bit loop, so it sits right after DATA in the word.
- START and STOP aren't data bits. On the bus they are SDA changing *while SCL is high*, which a data bit must never do. Each needs its own sequence of SCL and SDA moves (program words 18–29), and the host's bit decides when it runs.

Two alternatives would let the TX word be data only. Both are worse:

| Option | How it works | Cost |
|---|---|---|
| Fixed transaction shape | The program always runs START, byte, …, STOP | No choice of byte count, no repeated START, no NAK on the last read |
| Host bit-bangs | Each word is raw SDA/SCL levels, like the UART samples | The host does all the I2C timing, and SPI traffic grows about 16× |

### Why the I2C and SPI programs need a no-op word

Results arrive late: a byte takes longer on the device bus than an SPI frame, and its RX word only appears when the byte has finished. So after its last command, the host still needs frames just to read, and each of those frames also pushes a TX word:

```
 SPI frames:  [ cmd A ] [ cmd B ] [ filler ] [ filler ]
 host gets:    empty     empty    result A   result B
```

Without VALID, every 16-bit value is a command:
- **I2C:** `16'h0000` would mean "send byte 0x00, controller ACK". The SM would clock 9 more SCL pulses after the STOP with no START, then leave SCL low and the bus stuck.
- **SPI:** `16'h0000` would select the peripheral and send it an extra 0x00 byte.

With VALID, `16'h0000` is pulled and skipped, and nothing happens on the bus. UART doesn't need this, because `16'hFFFF` is already harmless.

## Tests

Every test also checks these invariants, counted every cycle:

| | UART | I2C | SPI |
|---|---|---|---|
| Image matches the hand encoding and expected config | yes | yes | yes |
| No GPIO fault | yes | yes | yes |
| No real TX word lost to a full TX FIFO (no-op words may be dropped) | yes | yes | yes |
| RX words carry the marker | yes | yes (exact RX word compared) | yes (exact RX word compared) |
| SM never stalls (all instructions non-blocking) | yes | n/a | n/a |
| Open drain: no bus pad driven high, only SDA/SCL driven or read | n/a | yes | n/a |
| Stalls only at `pull`/`push`, and only with the bus idle (CS_N high, SCK low) | n/a | n/a | yes |
| Device bus timing (SM cycles): 5 from CS_N low to the first SCK rise, SCK low 3 / high 3, CS hold 2, 8 bits per select, MOSI stable while SCK is high | n/a | n/a | yes |
| Only GPIO 4–7 written or read; no IRQ activity; PC never in config memory | n/a | n/a | yes |

### UART

| Test | Divisors | Checks |
|---|---|---|
| `test_program` | | Image matches the hand encoding and config (slot 26 may be a NOP, see [Programs](#programs-hex)); `frame_word` layout |
| `test_tx` | 3, 4 | Directions, idle level, exact bit timing, 8 bytes back to back with only the 2 padding slots between them |
| `test_rx_phases` | 3, 4 | Device frame starting at every cycle offset within a bit |
| `test_full_duplex` | 3, 4 | 8 bytes out while the device sends 8 different bytes in |
| `test_loopback` | 3, 2.5, 4 (SPI mode 3) | TX looped to RX |
| `test_rx_framing` | 3, 4 | Low stop bit: nothing pushed, TX still works, RX recovers. IRQ 4 set and stays set, only if the image has the `irq` instruction |
| `test_rx_fifo_full` | 3 | Host stops sending frames: RX keeps bytes 1–8, drops 9–10, receives again after reading |

### I2C

| Test | Divisors | Checks |
|---|---|---|
| `test_program` | | Image matches the hand encoding and config; command and RX word layouts |
| `test_idle` | 1 | Bus released after the load; no-op frames change nothing and return nothing |
| `test_write` / `test_read` | 1, 3 | Bus log (START, bytes, ACKs, repeated START, STOP), RX words, target memory |
| `test_write_read` | 1, 2.5, 1 (SPI mode 3) | Write then read back, two transactions |
| `test_addr_nak` | 1 | Unanswered address: host sees NAK, bus still works afterwards |
| `test_stretch` | 1 | Target stretches SCL by 5 and 40 cycles |
| `test_host_pause` | 1 | Host sends no frames mid-transaction: SCL held low, bus quiet, then continues |
| `test_rx_full` | 3 | 12 commands back to back, host stops reading: RX FIFO full, SM stalls at `push` with SCL low, nothing lost |
| `test_timing` | 1, 2 | SCL high time, SDA setup, no SDA change while SCL high |

### SPI

| Test | Divisors | Checks |
|---|---|---|
| `test_program` | | Image matches the hand encoding and config; TX and RX word layouts |
| `test_idle` | 4 | MISO input and MOSI/SCK/CS_N outputs, CS_N high, SM at `pull`; no-op frames select nothing and return nothing |
| `test_full_duplex` | 4, 2, 2.5, 4 (SPI mode 3) | 8 bytes out, 8 different peripheral replies back (including 0x00); MOSI bytes on the wire and as decoded by the peripheral |
| `test_loopback` | 4, 1 | MISO = MOSI, 16 bytes with 4 in flight, so both FIFOs wrap |
| `test_rx_full` | 8 | 12 bytes back to back, host stops reading: RX FIFO full, SM stalls at `push` with the next byte in ISR and CS_N high, no new transfer, nothing lost; one more byte afterwards |

### Bug injection

Each bug below was put in a scratch copy and made the named test fail:

| Bug | Caught by |
|---|---|
| RX FIFO popped on every frame (ignores whether the frame carried an RX word) | UART, I2C |
| MISO returns the FIFO head even when the RX FIFO is empty | I2C |
| Frames written to the TX FIFO during the program load | UART |
| `tx_empty` true with one word left | I2C |
| Bidirectional `pad_out` inverted | I2C |
| No RX marker in the program | UART, I2C, SPI |
| No-op words not skipped | I2C, SPI (`test_idle`) |
| UART host sends the two halves of a byte in the wrong order | UART |
| UART host streams faster than the line rate | UART |
| I2C host keeps 3 commands in flight | I2C |
| SPI `push block` → `push noblock` | SPI (`test_rx_full`) |

The SPI program bugs were run on scratch copies of `spi.hex` with `test_program` skipped, so they reached the behavioural tests. With `test_program`, the image check catches each of them first.

## Gaps in the design

Limits of `pio_spi_top` that these tests work around rather than test. None are bugs in the blocks themselves; they are missing features of the top-level interface.

| Gap | Effect | Workaround in these tests | Possible fix |
|---|---|---|---|
| **No read-only frame.** After `loaded`, every SPI frame pushes its word into the TX FIFO. | A host that only wants to read must still send a word, and the program sees it as data. | A no-op word per program: `16'hFFFF` for UART; a VALID bit for I2C and SPI, costing 2 instructions each. | A frame type (e.g. a header bit or a second chip select) that reads without pushing. |
| **An empty RX FIFO reads as 0.** | The host can't tell "no data" from a real all-zero word. | Programs start ISR at all ones (`mov isr, ~null`), so a result is never 0. This uses up RX word bits: 16-bit results can't be returned. | Return a status word, or a valid bit, when the RX FIFO is empty. |
| **No FIFO levels for the host**, unless the program enables the status pins (`SHIFTCTRL[5:0]`; only the USB program does). | The host can't tell when the TX FIFO is full (words are dropped silently) or how many RX words are waiting. | Hosts pace themselves: UART streams at exactly the line rate, I2C keeps 1 command in flight, SPI at most 4. | Put TX/RX levels in a status word on MISO. |
| **TX words dropped silently** when the TX FIFO is full. | Lost data with no error. | The testbench monitors count drops of real words and require 0. | A sticky overflow flag in the status word. |
| **IRQ flags can't be read or cleared over SPI.** `irq_flags` is a top-level output only, and there is no clear input. | A UART framing error stays set until `rst`, and the SPI host can't see it. | `tb_uart` reads the `irq_flags` output directly, not over SPI. | Status word for reading; a clear command or input. |
| **One 16-bit word per ~142-clock frame** (host model with `CLK_DIV = 4`). | Bounds the data rate: the UART program needs one TX word per 64 SM cycles, so the clock divisor must be ≥ 2.5. | UART tests use divisors ≥ 2.5. | A faster SPI clock, or a denser UART TX format. |
| **Control inputs aren't reachable over SPI.** `en`, `restart`, `clkdiv_restart` and `clr_fault` are pins. | A host on SPI alone can't stop, restart or recover the SM after a GPIO fault. | Tied to constants (`en = 1`, the rest 0). | Command frames for them, or document them as pins. |
| **A new program needs `rst`.** `loaded` latches after 40 words. | No reload while running. | Each test resets and reloads. | Probably intended; worth documenting. |
| **16-pin GPIO map.** `pio_spi_top` passes `IN_ONLY 000F`, `BIDIR 0FF0`, `OUT_ONLY F000`, while `gpio_controller` now defaults to 20 pins (PR #22). | The top level doesn't match the current pin plan. | Tests use the 16-pin map. | Update `pio_spi_top`'s parameters; then recheck the tests' pin choices (UART RX GPIO 2, I2C 4–5, SPI 4–7). |
| **`pad_in` isn't synchronized** before the SM reads it. | Metastability risk on real asynchronous inputs (UART RX, I2C lines, MISO). Invisible in RTL simulation. | None. | A 2-flop synchronizer per input pad (adds 2 cycles of input latency; recheck UART/I2C timing). |

## Gaps in the testbenches

What these tests don't cover yet, roughly in order of importance:

1. **IRQ path, top level.** The assembler emits a NOP for `irq`, so `uart.hex` has no `irq` and nothing at the top level now checks that an SM `irq` reaches `irq_flags`. Fix: encode `irq` in `src/assembler/pio_assembler.py`, then regenerate `uart.hex`; the flag checks turn back on by themselves.
2. **Control inputs and faults.** `en`, `restart`, `clkdiv_restart` and `clr_fault` are tied off, and every test requires no GPIO fault. Nothing at the top level checks pausing, restarting, a real GPIO fault (safe pad state, `fault_cause`) or clearing it.
3. **SPI host link edge cases.** Only SPI modes 0 and 3 are used, the host's `CLK_DIV` is fixed at 4, and no test cuts a frame short with `cs_n`, sends a 41st word during the load, or overflows the TX FIFO on purpose to check the drop.
4. **Program switching.** Every test reloads the same program after `rst`. No test loads a different program into the same simulation to check that nothing from the old one survives.
5. **Device models are simple.**
   - SPI peripheral: mode 0 only, and its 2-flop SCK synchronizer is too slow at divisor 1, so tests that read it use divisor ≥ 2.
   - I2C: one target, no other controller (no arbitration), no glitches on the lines.
   - UART: the device runs at exactly the chip's baud rate. `test_rx_phases` covers phase, but not baud-rate error.
6. **Asynchronous inputs.** All pad inputs and the host's SPI signals change in step with `clk`, so the missing `pad_in` synchronizer can't show up here. Gate-level and timing simulations aren't run either.
7. **`test/integration/tb_pio_spi_top.sv`** prints `FAIL` but still ends with `$finish`, so `make` reports success even when it fails. It should `$fatal` on failure, and could move here as a general top-level test (TX overflow, reload, control inputs, faults, cut-short frames, items 2–4 above).
8. **Two copies of each program.** The hand encoding in each testbench must be updated with the `.pio`. That's deliberate (it checks the assembler), but it's a maintenance cost.
