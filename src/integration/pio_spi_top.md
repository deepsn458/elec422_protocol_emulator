# pio_spi_top: how the blocks connect

`src/pio_spi_top.sv` is one PIO state machine behind an SPI slave. An external SPI
host loads the program over SPI, then exchanges data words with the state
machine over the same bus. The state machine drives the pads through the GPIO
controller.

The host controller (`spi_master.sv`) is **not** inside `pio_spi_top`. It's a
test-only model that `tb_pio_spi_top.sv` connects to the top's SPI pins. It
appears in the diagrams below because it's the other end of every SPI frame.

Parameters as instantiated: `DATA_WIDTH = 16`, `FIFO_DEPTH = 8`,
`IMEM_XFER_CNT = 40`, `SYNC_STAGES = 2`.

## Block diagram

```mermaid
flowchart LR
    subgraph TB["tb_pio_spi_top (test only)"]
        M["spi_master<br/>u_master"]
        PADS["pad loopback<br/>pad_in = oe&out | ~oe&ext_in"]
    end

    subgraph TOP["pio_spi_top"]
        S["spi_slave<br/>u_spi"]
        STEER{{"load / run steering<br/>imem_we = rx_valid & ~loaded<br/>tx_we = rx_valid & loaded"}}
        LA["load_addr<br/>counter 0..39"]
        AMUX{{"addr mux<br/>loaded ? sm_mem_addr : load_addr<br/>A_REN = loaded & read_en"}}
        IMEM["IHP SRAM 64x16<br/>u_imem"]
        TXF["TX FIFO<br/>u_tx_fifo (4 x 16)"]
        RXF["RX FIFO<br/>u_rx_fifo (4 x 16)"]
        MISO{{"miso word select<br/>spi_tx_data = rx_empty ? 0 : rx_head<br/>rx_pop = rx_valid & miso_word_valid"}}
        SM["sm_no_smx_instr<br/>u_sm"]
        GPIO["gpio_controller<br/>u_gpio"]
        IRQ["irq_flags<br/>8-bit register"]
    end

    M -- "sclk, cs_n, mosi" --> S
    S -- "miso" --> M

    S -- "rx_data, rx_valid" --> STEER
    STEER -- "imem_we" --> LA
    STEER -- "imem_we → A_WEN<br/>rx_data → A_DIN" --> IMEM
    LA --> AMUX
    AMUX -- "A_ADDR, A_REN" --> IMEM
    STEER -- "tx_we → w_en<br/>rx_data → d_in" --> TXF

    S -- "loaded → imem_loaded" --> SM
    S -- "loaded" --> AMUX
    S -- "loaded" --> STEER

    SM -- "mem_addr, read_en" --> AMUX
    IMEM -- "A_DOUT → instr" --> SM

    TXF -- "head → tx_data<br/>tx_empty, tx_level" --> SM
    SM -- "tx_pop → r_en" --> TXF

    SM -- "rx_data → d_in<br/>rx_push → w_en" --> RXF
    RXF -- "rx_full, rx_level" --> SM
    RXF -- "head, rx_empty" --> MISO
    MISO -- "spi_tx_data → tx_data" --> S
    MISO -- "rx_pop → r_en" --> RXF

    SM -- "pins_we/wdata<br/>dirs_we/wdata<br/>pins_re" --> GPIO
    GPIO -- "gpio_in, gpio_fault" --> SM
    GPIO -- "pad_out, pad_oe" --> PADS
    PADS -- "pad_in" --> GPIO

    SM -- "irq_set, irq_clr" --> IRQ
    IRQ -- "irq_flags" --> SM
```

Plain-text summary of the same connections:

```
spi_master ──sclk, cs_n, mosi──► spi_slave
spi_master ◄──────miso────────── spi_slave

spi_slave ──rx_data──┬── loading (imem_we) ──► IHP SRAM [load_addr] ──instr────────► SM
                     └── running (tx_we) ────► TX FIFO ──head, tx_empty, tx_level──► SM
                                               TX FIFO ◄──tx_pop──────────────────── SM
                                      IHP SRAM [addr] ◄──mem_addr, read_en───────── SM

spi_slave ◄──head (0 if empty)── RX FIFO ◄──rx_data, rx_push──────────────────────── SM
          (popped at frame end)  RX FIFO ──rx_full, rx_level───────────────────────► SM

spi_slave ──loaded──► steering, SRAM address mux, SM imem_loaded

pads ◄──pad_out, pad_oe── gpio_controller ◄──pins_we/wdata, dirs_we/wdata, pins_re── SM
pads ──pad_in───────────► gpio_controller ──gpio_in, gpio_fault───────────────────► SM

irq_flags register ◄──irq_set, irq_clr── SM ;  irq_flags ──► SM
```

## Host SPI master ↔ spi_slave

| Signal | Direction | Notes |
|---|---|---|
| `sclk`, `cs_n`, `mosi` | master → slave | Treated as asynchronous by the slave; each goes through a 2-flop synchronizer. |
| `miso` | slave → master | The master samples it on `clk` with no synchronizer, so in the TB both run on the same `clk`. |
| `miso_oe` | slave → top output | High only while selected. The TB leaves it unconnected to the master. |
| `cpol`, `cpha` | TB → both | Must match on both sides and change only while `cs_n` is high. |

- Frames are 16 bits, MSB first, and full duplex. `cs_n` must rise between words.
- The master holds each sclk phase for `CLK_DIV = 4` clk cycles. The slave needs `f_clk >= 8 * f_sclk`, so keep `CLK_DIV >= 4`.
- On the host side, the TB drives `start` and `tx_data`, waits for `busy` to fall, and reads `rx_data`.

## Load / run steering

Every complete frame pulses `spi_rx_valid` with the word on `spi_rx_data`.
`spi_slave` counts words and latches `loaded` after the 40th.

| Phase | `imem_we` | `tx_we` | SRAM address | SRAM read enable | SM |
|---|---|---|---|---|---|
| Loading (`loaded = 0`) | `rx_valid` | 0 | `load_addr` (0 → 39) | 0 | Held in reset |
| Running (`loaded = 1`) | 0 | `rx_valid` | `sm_mem_addr` | `sm_read_en` | Runs |

- The 40 words are the assembler's hex image: 32 instruction slots, then 8 config words (CLKDIV, EXECCTRL, SHIFTCTRL, PINCTRL, low half first).
- The SM's reset is `external_rst || !loaded_q`. It leaves reset one cycle after `loaded`, boots by reading config words 32–39, then starts at PC 0.
- Only `rst` clears `loaded`. After a reset, the next 40 words load a new program.

## SM ↔ instruction SRAM

| SM port | Connection |
|---|---|
| `mem_addr` (6 bits) | SRAM `A_ADDR` while running |
| `read_en` | SRAM `A_REN`, gated by `loaded` |
| `instr` | SRAM `A_DOUT` |

- The SRAM read is synchronous. The SM drives `mem_addr` with the **next** PC, so `instr` holds the current PC's word.
- The write port takes `spi_rx_data[15:0]` and is used only while loading.
- SRAM controls are tied: `A_MEN = 1`, `A_DLY = 1`.

## TX FIFO (host → SM)

| FIFO port | Connection |
|---|---|
| `d_in`, `w_en` | `spi_rx_data`, `tx_we` (host words after loading) |
| `head` | SM `tx_data`, a combinational fall-through read |
| `r_en` | SM `tx_pop` |
| `wptr - rptr` | `tx_count` → SM `tx_level`; `tx_empty = (tx_count == 0)` |

- `head` is used instead of the registered `d_out`, because the SM pops and uses the word in the same cycle.
- A host word that arrives while the FIFO is full is dropped.

## RX FIFO (SM → host)

| FIFO port | Connection |
|---|---|
| `d_in`, `w_en` | SM `rx_data`, `rx_push` |
| `wptr - rptr` | `rx_count` → SM `rx_level`; `rx_full = (rx_count == 4)` |
| `head` | `spi_slave` `tx_data` (0 when the FIFO is empty) |
| `r_en` | `rx_pop = spi_rx_valid & miso_word_valid` |

- The slave loads `tx_data` into its shift register while its synchronized `cs_n` is high.
- The top synchronizes `cs_n` the same way and sets `miso_word_valid` if a real RX word was loaded at the start of the frame.
- That word is popped only when the frame completes. A frame cut short pops nothing, and a word the SM pushes mid-frame waits for the next frame.
- The result: each frame returns the oldest RX word, or 0 if the RX FIFO was empty when the frame started.

## SM ↔ gpio_controller ↔ pads

| Signal | Direction | Meaning |
|---|---|---|
| `pins_we`, `pins_wdata` | SM → GPIO | Per-pin output-value writes (SET/OUT/MOV/side-set) |
| `dirs_we`, `dirs_wdata` | SM → GPIO | Per-pin direction writes |
| `pins_re` | SM → GPIO | Pins the SM reads this cycle (for read-permission checks) |
| `gpio_in` | GPIO → SM | `pad_in` masked to readable pins |
| `gpio_fault` | GPIO → SM | Illegal access this cycle; the SM jumps to `FAULT_VEC` |
| `pad_out`, `pad_oe` / `pad_in` | GPIO ↔ pads | Pads |
| `clr_fault` / `fault`, `fault_cause` | top ports | Sticky fault status and clear |

- Pin map passed from the top: GPIO 0–3 input only (`000F`), 4–11 bidirectional (`0FF0`), 12–15 output only (`F000`). `SAFE_OUT = 0`.
- An illegal access raises a fault:
  - driving an input-only pin;
  - a direction write to an output-only pin;
  - reading an output-only pin.
- While faulted, the GPIO controller sets the bidirectional pins to inputs and holds the outputs at `SAFE_OUT`.
- In the TB, pads loop back: a driven pad reads its own level, otherwise `ext_in`.

## IRQ flags

There is no IRQ block yet. `irq_flags` is an 8-bit register in the top:
`irq_flags <= (irq_flags & ~irq_clr) | irq_set`. The SM drives `irq_set`/`irq_clr` and reads `irq_flags` (for `wait irq`). The register is also a top-level output so you can observe it.

## Top-level control ports

| Port | Goes to |
|---|---|
| `clk`, `rst` | Every block (`rst` is synchronous, active high) |
| `en`, `restart`, `clkdiv_restart` | SM `en` / `restart` / `clkdiv_restart` |
| `loaded` | Output copy of `spi_slave.loaded` |

## Notes

- **Pin map mismatch:** PR #22 changed `gpio_controller`'s defaults to a 20-pin map (0–4 input, 5–12 bidirectional, 13–19 output). `pio_spi_top` still passes the old 16-pin map explicitly. That's consistent inside this top, but needs updating if this top moves to the 20-pin layout.
- **Pad synchronizer:** `pad_in` goes through `SYNC_STAGES` (2) flip-flops before the GPIO controller, so programs see pins 2 clocks late. A program that waits for its own output to read back can take one more cycle at a clock divisor of 1.
- **Host status pins:** `SHIFTCTRL[5:0]` can put "RX FIFO not empty" and "TX FIFO full" on GPIOs 12-15. See the header of `pio_spi_top.sv`.
- **Tests that cover these connections:**
  - `tb_pio_spi_top.sv`: end to end, with the host master.
  - `tb_spi_imem_sm.sv`: load and boot.
  - `tb_sm_imem.sv`, `tb_sm_tx_fifo.sv`, `tb_sm_rx_fifo.sv`, `tb_sm_gpio.sv`: one SM connection each (see `test/integration/sm_integration.md`).
