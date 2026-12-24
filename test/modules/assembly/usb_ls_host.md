# usb_ls_host.pio: low-speed USB host on one state machine (draft)

The program needs RTL that is not in `src/` yet, so it cannot run on the current design.

## Instruction count: 32 of 32

| Part | Slots | Addresses |
|---|---|---|
| Command dispatch | 1 | 0 |
| RX: wait for reply | 4 | 1-4 |
| RX: sample and resync | 8 | 5-12 |
| RX: report, ACK decision | 5 | 13-17 |
| TX: NRZI and bit loop | 7 | 18-24 |
| TX: end of packet | 5 | 25-29 |
| Direct line control | 2 | 30-31 |

## Split of work

- **PIO:** bit timing, NRZI encoding, EOP, RX sampling and resync, reply timeout, sending or withholding ACK.
- **Controller:** CRC5/CRC16 generation, TX bit stuffing, RX NRZI decoding and unstuffing, data toggle, retries,
  bus reset timing, 1 ms keep-alive, enumeration.
- **New hardware:** RX CRC16 check, which does its own NRZI decoding and unstuffing.

## Required RTL

1. Two-flop synchronizers on `pad_in`.
2. RX checker, fed by each `in pins, 1` sample of D+ and D-. It finds SYNC, decodes, skips the PID, runs CRC16
   and freezes at the first SE0 sample.
   - `in usb, 16` (IN source 4) reads `{CRC good, 11'b0, samples mod 16}`.
   - `mov x, usb` (MOV source 4) reads all ones if CRC is good, else 0, and restarts the checker.
3. 8-word FIFOs, or TX-full flow control to the controller.
4. An "RX not empty" pin, or equivalent: an empty RX FIFO reads as 0, which is also valid data.

SPI reads that push `0x0000` are harmless here, because an all-zero command word is a no-op.

## Reading a reply

The RX FIFO holds raw D+ samples, 16 per word, first sample in bit 0. The last two words are the partial word
(its samples are in the top `samples mod 16` bits) and the status word. After NRZI decoding and unstuffing,
drop the last 0-7 bits that do not make a whole byte: they are samples of the EOP.

Every RX command must be followed by the ACK words, even when no ACK is expected (SETUP, OUT). Without a good
data CRC the program runs the ACK with the drivers off.

## Known limits

- The ACK starts 1.6-7.5 bit times after the device's EOP. The USB minimum is 2. The spread comes from detecting
  EOP by "D+ low too long" instead of SE0. An SE0 flag from the RX checker would fix it, but no slots are free.
- TX underrun is not detected: the controller must keep the TX FIFO fed during a packet.
- Electrical behaviour (edge rates, single-ended receivers) has not been simulated.
