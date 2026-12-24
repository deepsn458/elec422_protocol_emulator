drc off
crashbackups stop
# PDK setup for reading the SRAM layout.
source /pdk/ihp-sg13cmos5l/libs.tech/magic/read_sram_gds.tcl
# Flatten the SRAM's sub-cells (without this, ext2sim loses its word lines),
# but keep the SRAM itself as one cell, so its pins keep their names
# (RM_IHPSG13_1P_64x16_c2_0/A_DOUT<0> ...). clean_sim.py needs those names to
# remove the SRAM.
gds flatglob {RM_IHPSG13_1P_[A-Z]*}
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
