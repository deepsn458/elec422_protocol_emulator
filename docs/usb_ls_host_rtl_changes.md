# Low-speed USB host: what breaks today, and proposed RTL changes

The draft program `test/top/assembly/usb_ls_host.pio` makes the PIO block a low-speed (1.5 Mbit/s) USB host
between a main controller (SPI) and a USB device. It uses all 32 instruction slots. Program details are in
[usb_ls_host.md](../test/top/usb_ls_host.md).

**Status: changes 1-4 are now in `src/`, and `make sim_top_usb_ls_host` tests them. Changes 5 and 6 are not done.**
Part A describes the RTL before those changes. "Prototype" means a scratch copy of the RTL with changes 1-3 and a
testbench stand-in for change 4.

## A. What breaks

### Simulation results

Each run did 840 IN transactions, plus SETUP, NAK, corrupted-data and no-reply cases. The simulated device had
0 and +/-1.5% clock error and replied 2 to 6.5 bit times after the host's packet. SPI ran at 3.125 MHz.

| RTL | FIFO depth | Result |
|---|---|---|
| Current | 4 (as built) | Fails: command words are lost, and most IN transactions do not complete |
| Current | 8 | All 840 INs fail: data arrives, but no ACK is ever sent. Every other check passes |
| Prototype | 4 | Fails, for the same reason as the current RTL at depth 4 |
| Prototype | 8 | **All checks pass** |

### Causes

| # | Problem | Effect | Evidence |
|---|---|---|---|
| A1 | No CRC16 check on received data | IN/MOV source 4 reads 0, so the program treats every packet as bad and never ACKs. The device keeps resending | Simulated |
| A2 | FIFOs hold 4 words | A SETUP transaction is about 13-15 words and a data reply up to 8. Extra TX words are silently dropped | Simulated |
| A3 | No TX-full or RX-not-empty indication | The controller cannot pace itself. An empty RX FIFO reads as 0, which is also valid data | From the RTL |
| A4 | GPIO inputs are not synchronized | D+/D- are asynchronous to `clk`, so sampling them risks metastability | From the RTL. RTL simulation cannot show it |

### Problems that remain with changes 1-4

| # | Problem | Effect | Evidence |
|---|---|---|---|
| A5 | A packet cannot pause once it starts | If the controller stops feeding the TX FIFO, the packet is corrupted, and nothing reports it | Simulated, below |
| A6 | The end of a packet is inferred from "D+ low too long" | The ACK starts 1.6-7.5 bit times after the device's packet. USB requires at least 2 | Simulated |

Controller pauses tolerated by the prototype with 8-word FIFOs, pausing in every transaction:

| Pause position in the token | OK | Fails |
|---|---|---|
| Before its second data word | 5 us (limit depends on the SPI frame time) | 8 us |
| Before the word after that | 8 us | 15 us |

**SPI latency is not in this list.** The controller queues the token, the receive command and the ACK in advance,
and the chip decides whether to send the ACK. What remains is the feeding requirement in A5.

## B. Proposed RTL changes

| # | Change | Fixes | Files | Added flip-flops (estimate) | Status |
|---|---|---|---|---|---|
| 1 | Two-flop synchronizer on `pad_in` | A4 | `pio_spi_top.sv` | 24-32 | **Done** |
| 2 | USB receive checker | A1 | new module, `sm_no_smx_instr.sv` | about 34 | **Done** |
| 3 | 8-word TX and RX FIFOs | A2 | `pio_spi_top.sv`, `sm_no_smx_instr.sv` | about 132 | **Done** |
| 4 | RX-not-empty and TX-full status | A3 | `pio_spi_top.sv`, `sm_no_smx_instr.sv` | 6 (pin selection) | **Done** |
| 5 | End-of-packet (SE0) detection in the checker | A6 | checker, `sm_no_smx_instr.sv` | a few | Not tried |
| 6 | 16-word TX FIFO and a "go" signal | A5 | `pio_spi_top.sv`, `sm_no_smx_instr.sv` | about 131 more than change 3 | Not tried |

Estimates count flip-flops only. No version has been synthesized, so the fit in the 6x4 tile area is unknown.

### Details

1. **Synchronizer.** Adds 2 clocks of input delay for every program. Effect on existing tests: at clock divisor 1 the I2C
   program's bits are 1 clock longer, because it waits for its own SCL to read back high.
2. **Receive checker.** Watches each `in pins, 1` sample. It finds SYNC, undoes NRZI and bit stuffing, skips the PID,
   runs CRC16, and stops at SE0. The program reads it through source code 4, which is reserved and reads 0 today:
   - `in usb, 16`: `{CRC good, 11'b0, samples mod 16}`
   - `mov x, usb`: all ones if the CRC is good, else 0. Also restarts the checker.
3. **8-word FIFOs.** Set `FIFO_DEPTH = 8` and widen `tx_level`/`rx_level` from 3 to 4 bits, including the
   `MOV STATUS` comparison.
4. **Status signals.** Routed to any of the output GPIOs `uo[7:4]`, chosen by the program's configuration (see
   "Pin selection" below).
5. **SE0 detection.** One option is to use the reserved `WAIT` source 3 to mean "the device's packet has ended, plus a
   minimum gap". It would replace the existing `wait 1 pin 1`, so it needs no extra instruction slot.
6. **16-word TX FIFO and "go".** While "go" is low, the state machine sees the TX FIFO as empty, so nothing starts.
   The controller loads the whole transaction, raises "go", and holds it high until the transaction ends. This needs no
   instruction slot. "Go" can be any of the input GPIOs `ui[6:3]`. `tx_level` needs 5 bits.

### Pin selection

Decided: the status and "go" pins are configurable, not fixed. `PINCTRL` has no free field for this (only four
scattered unused bits), so the proposal is to use `SHIFTCTRL[15:0]`, which the RTL ignores today:

| Bits | Field | Meaning |
|---|---|---|
| `[2]`, `[1:0]` | RX_NE_EN, RX_NE_SEL | Drive RX-not-empty on `uo[4 + SEL]` |
| `[5]`, `[4:3]` | TX_FULL_EN, TX_FULL_SEL | Drive TX-full on `uo[4 + SEL]` |
| `[8]`, `[7:6]` | GO_EN, GO_SEL | Gate the TX FIFO with `ui[3 + SEL]` |
| `[15:9]` | - | Reserved, write 0 |

- All-zero means off, so programs that leave these bits at 0 behave as they do now.
- RX-not-empty describes the current frame's word while CS_N is low, and the RX FIFO between frames.
- `GO_EN` and `GO_SEL` are part of change 6 and do nothing yet.
- An enabled status signal replaces the program's output on that pin. The two status signals must use different pins.
- The fields load at boot with the rest of the configuration, so the status pins are not valid while a program is
  being loaded.
- Example: RX-not-empty on `uo[4]` and TX-full on `uo[5]` is `SHIFTCTRL[15:0] = 0x002C` (`0x012C` with "go" on `ui[3]`).

### Choice to make: how to handle A5

| Option | Benefit | Cost |
|---|---|---|
| 8-word FIFO, controller uses DMA | No RTL beyond change 3 | The controller must never pause mid-transaction |
| 16-word TX FIFO and "go" (change 6) | Works with a slow or busy controller | About 128 more flip-flops and an input pin |
| Faster SPI | More margin | SPI slave redesign, and still no guarantee |

### Recommended order

1. Done: changes 1-4, plus the simulation as a repo test.
2. Add change 5 and confirm that the ACK starts 2-7.5 bit times after the device's packet.
3. Synthesize with 8-word and 16-word TX FIFOs, then choose between DMA and change 6 based on area.

Not covered yet: electrical behaviour (3.3 V levels, edge rates, transceiver), full enumeration, and hubs.
