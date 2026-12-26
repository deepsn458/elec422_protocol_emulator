## How it works

This project is a programmable I/O (PIO) block, modeled on the RP2040's PIO
state machines. A host loads a small program into it over SPI. The program
then generates or decodes a digital protocol on the GPIO pins, such as UART,
SPI, I2C or a square wave. While it runs, the host exchanges data with the
program over the same SPI bus.

The design has these blocks:

- **SPI slave:** SPI mode 0, 16-bit words, MSB first. It receives the program
  and then carries data in both directions.
- **Instruction memory:** an IHP 64 x 16-bit SRAM macro. It holds 32
  instruction slots followed by 8 configuration words.
- **PIO state machine:** runs the RP2040 PIO instruction set (`JMP`, `WAIT`,
  `IN`, `OUT`, `PUSH`, `PULL`, `MOV`, `IRQ`, `SET`). It has:
  - scratch registers X and Y;
  - input and output shift registers with autopush and autopull;
  - side-set and per-instruction delays;
  - program wrap;
  - a 16.8 fractional clock divider.

  Its configuration registers use the RP2040's `CLKDIV`, `EXECCTRL`,
  `SHIFTCTRL` and `PINCTRL` bit layouts.
- **Two 8-word FIFOs.** The TX FIFO carries data from the host to the state
  machine (`PULL`/`OUT`). The RX FIFO carries data from the state machine to
  the host (`IN`/`PUSH`).
- **GPIO controller:** maps the state machine's 16 logical GPIOs to the pins
  and checks every pin access at run time (see the GPIO faults section below).

### Operation

1. **Loading.** After reset, the first 40 SPI words are written to the
   instruction memory in order:
   - words 0-31 are the program;
   - words 32-39 are the configuration, as two 16-bit halves (low half
     first) of each of `CLKDIV`, `EXECCTRL`, `SHIFTCTRL` and `PINCTRL`.

   The assembler in `src/assembler/pio_assembler.py` writes a `.pio` program
   out as a 40-word hex image in exactly this order. `uo[2]` (program loaded)
   goes high after the 40th word.
2. **Boot.** The state machine reads the 8 configuration words, then starts
   running the program at address 0.
3. **Running.** Each SPI frame is full duplex:
   - The word the host sends is pushed into the TX FIFO. It is dropped if the
     FIFO is full.
   - The word the host receives is the oldest word in the RX FIFO, or 0 if the
     RX FIFO was empty when the frame started.

   A word the program pushes during a frame is returned in the next frame.

Only a reset (`rst_n` low) returns the chip to loading. After a reset, the
next 40 words are treated as a new program. The state machine only runs while
`ena` is high.

### GPIO map

The program sees 16 logical GPIOs. Each one has a fixed type:

| Logical GPIO | Type | Pins |
|---|---|---|
| 0-3 | Input only | `ui[3]`-`ui[6]` |
| 4-11 | Bidirectional | `uio[0]`-`uio[7]` |
| 12-15 | Output only | `uo[4]`-`uo[7]` |

For example, `SET_BASE = 4` in `PINCTRL` makes `set pins` drive `uio[0]`
first.

### Host status pins

A program can put FIFO status on the output-only pins, in place of its own
output there. The low bits of `SHIFTCTRL` choose the pins (all zero = off):

| `SHIFTCTRL` bits | Meaning |
|---|---|
| `[2]`, `[1:0]` = n | RX FIFO not empty, on `uo[4+n]` |
| `[5]`, `[4:3]` = n | TX FIFO full, on `uo[4+n]` |

Use different pins for the two. Check "TX FIFO full" before starting a frame.
Check "RX FIFO not empty" while CS_N is low: it then tells whether the word in
that frame is real data. The pins are valid once the program has booted.

### GPIO faults

The GPIO controller checks every pin access the program makes. These accesses
are faults:

- driving an input-only pin;
- changing the direction of a pin that is not bidirectional;
- reading an output-only pin.

On a fault:

- The access is blocked, and the program jumps to its fault handler address
  (`EXECCTRL[23:19]`).
- `uo[3]` (GPIO fault) goes high and stays high.
- All bidirectional pins switch to inputs, and the output-only pins are held
  at 0, until the host clears the fault with a rising edge on `ui[7]`.

### Differences from the RP2040 PIO

- There is one state machine, with 16-bit data paths and 8-word FIFOs.
- `IN` and `MOV` source 4 read a CRC16 checker for received low-speed USB
  packets, and `SHIFTCTRL[5:0]` selects the host status pins.
- The program has 32 instruction slots.
- `OUT EXEC`, `MOV EXEC` and forced instructions are not supported.
- `EXECCTRL[23:19]` holds the fault handler address instead of
  `OUT_EN_SEL`.
- The IRQ flags are internal: programs can set, clear and wait on them, but
  they are not brought out to a pin.

## How to test

Any SPI host can load and talk to the design, using SPI mode 0, 16-bit
words, MSB first:

| Signal | Pin |
|---|---|
| MOSI | `ui[0]` |
| SCLK | `ui[1]` |
| CS_N | `ui[2]` |
| MISO | `uo[0]` |

- Raise CS_N between words.
- Keep SCLK at no more than 1/8 of the project clock: 3.125 MHz at the
  25 MHz design clock.

To test:

1. **Write a program** in PIO assembly (a `.pio` file) and set the registers with
   `.set_execctrl`, `.set_shiftctrl`, `.set_pinctrl` and `.set_clkdiv`. Then
   assemble it:

   ```sh
   python3 src/assembler/pio_assembler.py program.pio -o program.hex --show-config
   ```

2. **Reset the design** (`rst_n` low, then high) with `ena` high.
3. **Send the 40 words** of `program.hex` as 40 SPI frames. `uo[2]` goes high
   after the last one, and the program starts.
4. **Exchange data.** Send data words to the program and read its results back
   in the following frames.

**Example: SPI loopback.** This program echoes every word back to the host:

```
.program loopback
.set_execctrl  0x00001000       ; wrap 1 -> 0
.set_shiftctrl 0x000F0000       ; OUT/IN shift right, autopull, autopush

.wrap_target
    out x, 16
    in x, 16
.wrap
```

After loading, send `0x1234`, then `0xABCD`, then `0x0000`. The host receives
`0x0000`, then `0x1234`, then `0xABCD`. Each word comes back one frame later.

**Example: square wave.** This program toggles `uio[0]` on every clock cycle,
which gives a square wave at half the project clock (12.5 MHz at 25 MHz):

```
.program square
.set_pinctrl 0x04000080         ; SET_COUNT 1, SET_BASE 4 (uio[0])

    set pindirs, 1
.wrap_target
    set pins, 1
    set pins, 0
.wrap
```

To slow it down, set `CLKDIV` with `.set_clkdiv`.

**GPIO fault test.** Load a program that drives an input-only pin, for example
`SET_BASE = 0`. `uo[3]` goes high. A rising edge on `ui[7]` clears it.

The simulation testbenches in `test/` cover each block and the whole chip; see
`test/README.md`.

## External hardware

- Any SPI host, to load programs and exchange data.
- Any peripheral the program talks to on the GPIO pins, for example a UART,
  I2C or SPI device, LEDs, or a logic analyzer to watch the generated waveforms.
