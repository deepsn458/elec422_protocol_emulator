drc off
crashbackups stop
# PDK setup for reading the SRAM layout.
source /pdk/ihp-sg13cmos5l/libs.tech/magic/read_sram_gds.tcl
# Flatten the SRAM. Without these two lines, ext2sim loses its word lines.
gds flatglob RM_IHPSG13_*
gds flatglob RSC_IHPSG13_*
gds read /workspace/runs/wokwi/final/gds/tt_um_deepsn458_pio_spi_top.gds
load tt_um_deepsn458_pio_spi_top
select top cell
# The default style writes SPICE subcircuits, which gives an empty .sim file.
extract style ngspice(lvs)
extract no all
extract do local
extract all
ext2sim labels on
ext2sim -o top.sim tt_um_deepsn458_pio_spi_top
puts EXTRACT_DONE
quit -noprompt