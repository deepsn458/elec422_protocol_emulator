# Low-speed USB host: what breaks today, and proposed RTL changes

The draft program `test/modules/assembly/usb_ls_host.pio` makes the PIO block a low-speed (1.5 Mbit/s) USB host
between a main controller (SPI) and a USB device. It uses all 32 instruction slots. Program details are in
[usb_ls_host.md](../test/modules/assembly/usb_ls_host.md).

None of the RTL changes below are in `src/`. "Prototype" means a scratch copy of the RTL with changes 1-3 and a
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
| Before its second data word | 5 us | 8 us |
| Before the word after that | 8 us | 15 us |

**SPI latency is not in this list.** The controller queues the token, the receive command and the ACK in advance,
and the chip decides whether to send the ACK. What remains is the feeding requirement in A5.

## B. Proposed RTL changes

| # | Change | Fixes | Files | Added flip-flops (estimate) | Status |
|---|---|---|---|---|---|
| 1 | Two-flop synchronizer on `pad_in` | A4 | `pio_spi_top.sv` | 24-32 | Prototyped |
| 2 | USB receive checker | A1 | new module, `sm_no_smx_instr.sv` | about 34 | Prototyped |
| 3 | 8-word TX and RX FIFOs | A2 | `pio_spi_top.sv`, `sm_no_smx_instr.sv` | about 132 | Prototyped |
| 4 | RX-not-empty and TX-full status | A3 | `pio_spi_top.sv`, `project.v` | 0 | RX-not-empty emulated in the testbench; TX-full not tried |
| 5 | End-of-packet (SE0) detection in the checker | A6 | checker, `sm_no_smx_instr.sv` | a few | Not tried |
| 6 | 16-word TX FIFO and a "go" signal | A5 | `pio_spi_top.sv`, `project.v` | about 128 more than change 3 | Not tried |

Estimates count flip-flops only. No version has been synthesized, so the fit in the 6x4 tile area is unknown.

### Details

1. **Synchronizer.** Adds 2 clocks of input delay for every program. Re-run the existing I2C, SPI and UART tests.
2. **Receive checker.** Watches each `in pins, 1` sample. It finds SYNC, undoes NRZI and bit stuffing, skips the PID,
   runs CRC16, and stops at SE0. The program reads it through source code 4, which is reserved and reads 0 today:
   - `in usb, 16`: `{CRC good, 11'b0, samples mod 16}`
   - `mov x, usb`: all ones if the CRC is good, else 0. Also restarts the checker.
3. **8-word FIFOs.** Set `FIFO_DEPTH = 8` and widen `tx_level`/`rx_level` from 3 to 4 bits, including the
   `MOV STATUS` comparison.
4. **Status signals.** All `uo` pins are assigned, so this needs a pin to be reused: `uo[1]` (MISO output enable) or
   one of the output GPIOs `uo[7:4]`.
5. **SE0 detection.** One option is to use the reserved `WAIT` source 3 to mean "the device's packet has ended, plus a
   minimum gap". It would replace the existing `wait 1 pin 1`, so it needs no extra instruction slot.
6. **16-word TX FIFO and "go".** Transmission starts only when the whole transaction is loaded, so controller pauses no
   longer matter. "Go" needs an input, and all `ui` pins are assigned, so it would reuse one of the input GPIOs
   `ui[6:3]`. `tx_level` needs 5 bits.

### Choice to make: how to handle A5

| Option | Benefit | Cost |
|---|---|---|
| 8-word FIFO, controller uses DMA | No RTL beyond change 3 | The controller must never pause mid-transaction |
| 16-word TX FIFO and "go" (change 6) | Works with a slow or busy controller | About 128 more flip-flops and an input pin |
| Faster SPI | More margin | SPI slave redesign, and still no guarantee |

### Recommended order

1. Add changes 1-4, plus the simulation as a repo test. This is the smallest set that passed.
2. Add change 5 and confirm that the ACK starts 2-7.5 bit times after the device's packet.
3. Synthesize with 8-word and 16-word TX FIFOs, then choose between DMA and change 6 based on area.

Not covered yet: electrical behaviour (3.3 V levels, edge rates, transceiver), full enumeration, and hubs.
