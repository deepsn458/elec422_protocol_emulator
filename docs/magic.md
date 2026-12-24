# Viewing the layout in Magic

Magic is a layout viewer and editor. It is in the LibreLane image, so you don't
install it yourself. It runs in a Docker container and opens its windows on an
X server on your computer:

| Your computer | X server | Setup |
|---|---|---|
| macOS | XQuartz | One-time setting, below |
| Windows | WSLg, part of WSL 2 | None |
| Linux | Your desktop | None |

To only look at the layout, `task docker:render-gds` is quicker: it writes an
SVG you can open in a browser.

## Tasks

Run these from the repository root in your computer's terminal, not in the dev
container, which has no `task` or `docker`:

| Task | What it does |
|---|---|
| `task docker:magic-setup` | Starts the X server and lets Docker containers draw on it |
| `task docker:magic` | Opens Magic with the `ihp-sg13cmos5l` technology and no layout |
| `task docker:magic-gds` | Opens Magic with the final GDS loaded |

## One-time setup on macOS

1. Install XQuartz if you don't have it: `brew install --cask xquartz`.
2. Open XQuartz, go to **Settings → Security**, and turn on **Allow connections
   from network clients**. Docker containers connect to XQuartz over the
   network, even though they run on the same computer.
3. Quit XQuartz.

`task docker:magic-setup` checks both of these and tells you if either is
missing.

## Opening Magic

1. Run `task docker:magic-setup`. On macOS this opens XQuartz and allows
   connections from Docker. It lasts until XQuartz quits, so run it again after
   restarting XQuartz or your computer. On Windows and Linux it only checks that
   a display exists.
2. Run one of:
   - `task docker:magic-gds` to open the chip. It needs a GDS from
     `task docker:harden`, and it takes about 30 seconds to load.
   - `task docker:magic` to open Magic with nothing loaded.

Magic opens two windows: the layout, and a console where you type commands. Its
messages also go to the console, not to your terminal.

Close Magic with `quit` in the console. The task then returns.

## Where files go

Magic's working folder is `runs/magic/`, which git ignores. Anything Magic
saves (`.mag`, `.ext` or `.spice` files) goes there, and your repository is
mounted at `/workspace` inside the container.

**Changes you make in Magic don't affect the chip.** The GDS that gets
submitted comes from `task docker:harden`. Treat Magic as a viewer.

## Useful commands

Type these in the console window:

| Command | What it does |
|---|---|
| `view` | Zoom to fit the whole layout |
| `expand` / `unexpand` | Show or hide the inside of the cells under the box |
| `select top cell` | Select the whole chip |
| `what` | List what is selected |
| `box` | Show the size and position of the box |
| `zoom 2` / `zoom 0.5` | Zoom out or in |

In the layout window, the left mouse button sets the box's lower-left corner
and the right button sets its upper-right corner. Avoid the middle button: it
paints the layer under the cursor into the box.

## What `docker:magic-gds` loads

The task writes `runs/magic/load_gds.tcl` and passes it to Magic:

```tcl
source /pdk/ihp-sg13cmos5l/libs.tech/magic/read_sram_gds.tcl
gds read /workspace/runs/wokwi/final/gds/tt_um_deepsn458_pio_spi_top.gds
load tt_um_deepsn458_pio_spi_top
select top cell
view
```

The first line is the PDK's setup for reading the SRAM macro's layout.

## If it fails

| What you see | Likely cause | What to do |
|---|---|---|
| `task: command not found` | You're in the dev container | `exit`, then run the task from your computer's terminal |
| `XQuartz refuses connections from Docker` | The network setting is off | Do the one-time setup above |
| `No X server is accepting connections` | XQuartz isn't running, or was restarted | Run `task docker:magic-setup` |
| `XQuartz is not accepting network connections` | The setting was changed while XQuartz was running | Quit XQuartz and run `task docker:magic-setup` again |
| `Run task docker:harden first` | There is no final GDS | Run `task docker:harden` (about 30 minutes) |
| `Fontconfig error: Cannot load default config file` | A missing font setting in the image | Nothing; it's harmless |
| Magic is slow | On Apple Silicon, the x86 image runs under emulation | Turn on Docker Desktop's Rosetta setting (see the README) |
