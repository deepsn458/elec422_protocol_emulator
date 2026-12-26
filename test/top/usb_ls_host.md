# usb_ls_host.pio: low-speed USB host on one state machine

Source: [assembly/usb_ls_host.pio](assembly/usb_ls_host.pio). Test: [tb_usb_ls_host.sv](tb_usb_ls_host.sv),
`make sim_top_usb_ls_host`.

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
- **Hardware (`usb_rx_check.sv`):** RX CRC16 check, which does its own NRZI decoding and unstuffing.

## Hardware it uses

- `in usb, 16` (IN source 4) reads `{CRC good, 11'b0, samples mod 16}`.
- `mov x, usb` (MOV source 4) reads all ones if the CRC is good, else 0, and restarts the checker.
- "RX not empty" on `uo[4]`: check it while CS_N is low. An empty RX FIFO reads as 0, which is also valid data.
- "TX full" on `uo[5]`: check it before starting a frame.

SPI frames sent only to read carry `0x0000`, which the program treats as a no-op.

## Reading a reply

The RX FIFO holds raw D+ samples, 16 per word, first sample in bit 0. The last two words are the partial word
(its samples are in the top `samples mod 16` bits) and the status word. After NRZI decoding and unstuffing,
drop the last 0-7 bits that do not make a whole byte: they are samples of the EOP.

Every RX command must be followed by the ACK words, even when no ACK is expected (SETUP, OUT). Without a good
data CRC the program runs the ACK with the drivers off.

## Known limits

- The ACK starts 1.6-7.5 bit times after the device's EOP. The USB minimum is 2. It is only early when the reply ends
  with a long run of D+ low (about 0.16% of random 2-byte payloads). The cause is detecting EOP by "D+ low too long"
  instead of SE0. No instruction slots are free to fix it in the program.
- TX underrun is not detected. Once a packet starts, each word must arrive within 16 bit times (10.7 us) of the one
  before. An SPI frame takes about 5.7-6 us at 3.125 MHz, so with nothing queued the controller can pause for at most
  about 4.5 us between frames.
- Electrical behaviour (edge rates, single-ended receivers) has not been simulated.
