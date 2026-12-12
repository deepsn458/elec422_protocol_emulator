![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# Tiny Tapeout Verilog Project Template

- [Read the documentation for project](docs/info.md)

## What is Tiny Tapeout?

Tiny Tapeout is an educational project that aims to make it easier and cheaper than ever to get your digital and analog designs manufactured on a real chip.

To learn more and get started, visit https://tinytapeout.com.

## Project setup

Install these on your host before running local RTL simulations:

- [Docker](https://docs.docker.com/get-docker/) with the Docker engine running. On Windows, use Docker Desktop with Linux containers and [enable WSL integration](https://docs.docker.com/desktop/features/wsl/) for the distro containing this repository.
- [Task](https://taskfile.dev/docs/installation/) in the terminal where you will run the commands below.

From the repository root, build the development image and open a container shell:

```sh
task docker:build
task docker:run
```

The repository is available at `/workspace` in the container, and the Python virtual environment is active automatically. Run the RTL simulation from that shell:

```sh
cd /workspace/test
make
```

SystemVerilog is the default. To run the cocotb tests instead:

```sh
make FLOW=cocotb
```

The default command also runs SystemVerilog module tests discovered in `test/modules/`. Run one directly with `make sim_tb_fifo` from `test/`; see [test/README.md](test/README.md).

The chip top is `tt_um_deepsn458_pio_spi_top` in `src/project.v`, which wraps `src/pio_spi_top.sv` for Tiny Tapeout. It uses SPI mode 0: `ui_in[0]` is MOSI, `ui_in[1]` is SCLK, and `ui_in[2]` is CS_N. `ui_in[6:3]` are four input GPIOs and `ui_in[7]` clears the GPIO fault on a rising edge. `uio[7:0]` are bidirectional GPIOs. `uo_out[7:4]` are four output GPIOs; `uo_out[3:0]` report fault, program loaded, MISO output enable, and MISO. The state machine runs when `ena` is high.

Use `exit` to leave the container. See [test/README.md](test/README.md) for more simulation options.

### Local hardening

Build the image, then run the hardening flow from the repository root:

```sh
task docker:build
task docker:harden
```

You can also run `make harden` from the repository root after building the image. The flow generates the Tiny Tapeout LibreLane configuration, hardens the design with the IHP SG13CMOS5L PDK (`ihp-sg13cmos5l`) in the official LibreLane container, and prints synthesis and clock warnings. On first use, `task docker:pdk` checks out IHP-Open-PDK at the commit Tiny Tapeout pins into the `elec422-protocol-emulator-pdk-cmos5l` Docker volume; build outputs are written to `runs/wokwi/`. Open the final GDS with `task docker:view-gds` (KLayout via WSLg/X11), or run `task docker:render-gds` for an SVG at `runs/wokwi/viewer/layout.svg`. See [docs/hardening.md](docs/hardening.md) for the full flow, the files involved, and the SRAM macro setup.

### Notes for macOS / Apple Silicon

- **Homebrew's `task` is the wrong program.** It installs Taskwarrior (a to-do list app), which answers `task docker:build` with "No matches." Install the Task runner instead: `brew uninstall task && brew install go-task`, then check that `task --version` prints `Task version: ...`.
- **Start Docker Desktop first** (`open -a Docker`). If Docker isn't running, `task` fails on the `docker info` check with "exit status 1".
- **The image is always x86 (`linux/amd64`).** On Apple Silicon it runs under emulation, because there is no prebuilt ARM klayout package and compiling it can run out of memory. For speed, enable **Settings → General → Use Rosetta for x86_64/amd64 emulation on Apple Silicon** in Docker Desktop.

## Set up your Verilog project

1. Add your Verilog files to the `src` folder.
2. Edit the [info.yaml](info.yaml) and update information about your project, paying special attention to the `source_files` and `top_module` properties. If you are upgrading an existing Tiny Tapeout project, check out our [online info.yaml migration tool](https://tinytapeout.github.io/tt-yaml-upgrade-tool/).
3. Edit [docs/info.md](docs/info.md) and add a description of your project.
4. Adapt the testbench to your design. See [test/README.md](test/README.md) for more information.

The GitHub action will automatically build the ASIC files using [LibreLane](https://www.zerotoasiccourse.com/terminology/librelane/).

## Enable GitHub actions to build the results page

- [Enabling GitHub Pages](https://tinytapeout.com/faq/#my-github-action-is-failing-on-the-pages-part)

## Resources

- [FAQ](https://tinytapeout.com/faq/)
- [Digital design lessons](https://tinytapeout.com/digital_design/)
- [Learn how semiconductors work](https://tinytapeout.com/siliwiz/)
- [Join the community](https://tinytapeout.com/discord)
- [Build your design locally](https://www.tinytapeout.com/guides/local-hardening/)

## What next?

- [Submit your design to the next shuttle](https://app.tinytapeout.com/).
- Edit [this README](README.md) and explain your design, how it works, and how to test it.
- Share your project on your social network of choice:
  - LinkedIn [#tinytapeout](https://www.linkedin.com/search/results/content/?keywords=%23tinytapeout) [@TinyTapeout](https://www.linkedin.com/company/100708654/)
  - Mastodon [#tinytapeout](https://chaos.social/tags/tinytapeout) [@matthewvenn](https://chaos.social/@matthewvenn)
  - X (formerly Twitter) [#tinytapeout](https://twitter.com/hashtag/tinytapeout) [@tinytapeout](https://twitter.com/tinytapeout)
  - Bluesky [@tinytapeout.com](https://bsky.app/profile/tinytapeout.com)
