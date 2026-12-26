# Makefile

# defaults
FLOW ?= sv
SIM ?= icarus
# Use the more efficient FST waveform format with Icarus.
FST ?= -fst
TOPLEVEL_LANG ?= verilog
SRC_DIR = $(CURDIR)/../src
SIM_OUTPUTS = $(abspath $(CURDIR)/../sim_outputs)
WAVEFORM_EXT = $(if $(strip $(FST)),fst,vcd)
export PYTHONDONTWRITEBYTECODE := 1

# CI's gate-level job (TinyTapeout/tt-gds-action/gl_test) runs
# `make clean; GATES=yes make` here, then requires test/results.xml with no
# "failure" in it. We don't use cocotb, so a gate-level run always uses the
# SystemVerilog flow (tb.v alone) and writes that results.xml itself.
ifeq ($(GATES),yes)
override FLOW := sv
endif
PROJECT_SOURCES = project.v pio_spi_top.sv $(patsubst $(SRC_DIR)/%,%,$(wildcard $(SRC_DIR)/modules/*.sv))
SRAM_MODEL_SOURCES = $(CURDIR)/ihp_sram/RM_IHPSG13_1P_core_behavioral.v $(CURDIR)/ihp_sram/RM_IHPSG13_1P_64x16_c2.v
MODULE_DIR = $(CURDIR)/modules
MODULE_NAMES = $(patsubst tb_%.sv,%,$(notdir $(wildcard $(MODULE_DIR)/tb_*.sv)))
MODULE_SIM_TARGETS = $(addprefix sim_tb_,$(MODULE_NAMES))
MODULE_COCOTB_NAMES = $(filter $(MODULE_NAMES),$(patsubst test_%.py,%,$(notdir $(wildcard $(MODULE_DIR)/test_*.py))))
MODULE_COCOTB_TARGETS = $(addprefix cocotb_tb_,$(MODULE_COCOTB_NAMES))
SM_SUBMODULE_SOURCES = $(addprefix $(SRC_DIR)/modules/,decode.sv isr.sv osr.sv regfile.sv clockdiv.sv program_counter.sv usb_rx_check.sv)
SM_SIM_EXES = $(addprefix $(SIM_OUTPUTS)/modules/sv/,$(addsuffix .$(WAVEFORM_EXT).vvp,sm sm_no_smx_instr))

# Integration tests wire several modules together. Glue RTL lives in
# src/ and testbenches in test/integration/. The src/, src/modules/, and
# src/integration/ directories are Icarus library directories (-y), so any module whose
# file is named <module>.sv is found without listing it.
INT_SRC_DIR = $(SRC_DIR)/integration
INT_DIR = $(CURDIR)/integration
RTL_LIB_ARGS = -y $(SRC_DIR) -y $(SRC_DIR)/modules -y $(INT_SRC_DIR) -Y .sv -I$(SRC_DIR)/modules -I$(INT_SRC_DIR) -I$(INT_DIR)
RTL_LIB_SOURCES = $(wildcard $(SRC_DIR)/*.sv) $(wildcard $(SRC_DIR)/modules/*.sv) $(wildcard $(INT_SRC_DIR)/*.sv)
INT_NAMES = $(patsubst tb_%.sv,%,$(notdir $(wildcard $(INT_DIR)/tb_*.sv)))
INT_SIM_TARGETS = $(addprefix sim_int_,$(INT_NAMES))
INT_COCOTB_NAMES = $(filter $(INT_NAMES),$(patsubst test_%.py,%,$(notdir $(wildcard $(INT_DIR)/test_*.py))))
INT_COCOTB_TARGETS = $(addprefix cocotb_int_,$(INT_COCOTB_NAMES))

# Top-level tests: the SPI host model (spi_master) driving pio_spi_top.
# Testbenches live in test/top/; sim_top_<name> runs test/top/tb_<name>.sv.
TOP_DIR = $(CURDIR)/top
TOP_NAMES = $(patsubst tb_%.sv,%,$(notdir $(wildcard $(TOP_DIR)/tb_*.sv)))
TOP_SIM_TARGETS = $(addprefix sim_top_,$(TOP_NAMES))

.DEFAULT_GOAL := all
.PHONY: all $(MODULE_SIM_TARGETS) $(MODULE_COCOTB_TARGETS) $(INT_SIM_TARGETS) $(INT_COCOTB_TARGETS) $(TOP_SIM_TARGETS)

# A module simulation runs each time it is requested, but recompiles only when
# its testbench or DUT changes.
$(MODULE_SIM_TARGETS): sim_tb_%: $(SIM_OUTPUTS)/modules/sv/%.$(WAVEFORM_EXT).vvp
	vvp $< $(FST) $(VVP_ARGS)

# Run-time arguments for tests that load a program image.
sim_tb_sm_spi: VVP_ARGS = +HEX=$(MODULE_DIR)/programs/spi_controller.hex

$(SIM_OUTPUTS)/modules/sv/%.$(WAVEFORM_EXT).vvp: $(MODULE_DIR)/tb_%.sv $(SRC_DIR)/modules/%.sv
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/modules/sv/$*.$(WAVEFORM_EXT)\" -s tb_$* -o $@ $^

# Both state-machine variants instantiate these shared submodules.
$(SM_SIM_EXES): $(SIM_OUTPUTS)/modules/sv/%.$(WAVEFORM_EXT).vvp: $(MODULE_DIR)/tb_%.sv $(SRC_DIR)/modules/%.sv $(SM_SUBMODULE_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/modules/sv/$*.$(WAVEFORM_EXT)\" -s tb_$* -o $@ $^

# The UART testbench runs on sm_no_smx_instr (there is no sm_uart.sv).
$(SIM_OUTPUTS)/modules/sv/sm_uart.$(WAVEFORM_EXT).vvp: $(MODULE_DIR)/tb_sm_uart.sv $(SRC_DIR)/modules/sm_no_smx_instr.sv $(SM_SUBMODULE_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/modules/sv/sm_uart.$(WAVEFORM_EXT)\" -s tb_sm_uart -o $@ $^

# The I2C testbench also runs on sm_no_smx_instr (there is no sm_i2c.sv).
$(SIM_OUTPUTS)/modules/sv/sm_i2c.$(WAVEFORM_EXT).vvp: $(MODULE_DIR)/tb_sm_i2c.sv $(SRC_DIR)/modules/sm_no_smx_instr.sv $(SM_SUBMODULE_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/modules/sv/sm_i2c.$(WAVEFORM_EXT)\" -s tb_sm_i2c -o $@ $^

# The SPI testbench runs on sm_no_smx_instr with the real FIFOs, GPIO
# controller and SPI slave (there is no sm_spi.sv).
$(SIM_OUTPUTS)/modules/sv/sm_spi.$(WAVEFORM_EXT).vvp: $(MODULE_DIR)/tb_sm_spi.sv $(SRC_DIR)/modules/sm_no_smx_instr.sv $(SM_SUBMODULE_SOURCES) $(addprefix $(SRC_DIR)/modules/,fifo.sv gpio_controller.sv spi_slave.sv)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/modules/sv/sm_spi.$(WAVEFORM_EXT)\" -s tb_sm_spi -o $@ $^

# Use the vendor functional view for SRAM tests; the RTL file is a synthesis stub.
$(SIM_OUTPUTS)/modules/sv/ihp_sram.$(WAVEFORM_EXT).vvp: $(MODULE_DIR)/tb_ihp_sram.sv $(SRAM_MODEL_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DFUNCTIONAL -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/modules/sv/ihp_sram.$(WAVEFORM_EXT)\" -s tb_ihp_sram -o $@ $^

# An integration simulation compiles only its testbench; every module it
# instantiates is pulled from the library directories. It recompiles when the
# testbench or any file in src/modules/ or src/integration/ changes.
$(INT_SIM_TARGETS): sim_int_%: $(SIM_OUTPUTS)/integration/sv/%.$(WAVEFORM_EXT).vvp
	vvp $< $(FST)

$(SIM_OUTPUTS)/integration/sv/%.$(WAVEFORM_EXT).vvp: $(INT_DIR)/tb_%.sv $(RTL_LIB_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/integration/sv/$*.$(WAVEFORM_EXT)\" $(RTL_LIB_ARGS) -s tb_$* -o $@ $<

# The program-load test uses the IHP SRAM functional model, which is not in
# the library directories and needs FUNCTIONAL defined.
$(SIM_OUTPUTS)/integration/sv/spi_imem_sm.$(WAVEFORM_EXT).vvp: $(INT_DIR)/tb_spi_imem_sm.sv $(RTL_LIB_SOURCES) $(SRAM_MODEL_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DFUNCTIONAL -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/integration/sv/spi_imem_sm.$(WAVEFORM_EXT)\" $(RTL_LIB_ARGS) -s tb_spi_imem_sm -o $@ $< $(SRAM_MODEL_SOURCES)

# SM <-> instruction memory (sm_integration.md) also uses the SRAM model.
$(SIM_OUTPUTS)/integration/sv/sm_imem.$(WAVEFORM_EXT).vvp: $(INT_DIR)/tb_sm_imem.sv $(INT_DIR)/sm_tb_common.svh $(RTL_LIB_SOURCES) $(SRAM_MODEL_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DFUNCTIONAL -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/integration/sv/sm_imem.$(WAVEFORM_EXT)\" $(RTL_LIB_ARGS) -s tb_sm_imem -o $@ $< $(SRAM_MODEL_SOURCES)

# The imem -> SM -> FIFOs / GPIO test also uses the SRAM model, and preloads
# it with the assembler's hex images, which assembler_test.py regenerates
# before every run (the images are read at run time, not compiled in).
ASM_OUTPUTS = $(INT_DIR)/assembler_test_outputs
.PHONY: imem_hex
imem_hex:
	@python3 $(INT_DIR)/assembler_test.py > /dev/null && echo "assembler: hex images regenerated" \
		|| { tail -n 20 $(ASM_OUTPUTS)/assembler_test.log; exit 1; }

sim_int_imem_to_gpio: imem_hex

$(SIM_OUTPUTS)/integration/sv/imem_to_gpio.$(WAVEFORM_EXT).vvp: $(INT_DIR)/tb_imem_to_gpio.sv $(RTL_LIB_SOURCES) $(SRAM_MODEL_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DFUNCTIONAL -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/integration/sv/imem_to_gpio.$(WAVEFORM_EXT)\" \
		-DHEX_DIR=\"$(ASM_OUTPUTS)/generated\" -DGOLDEN_DIR=\"$(ASM_OUTPUTS)/golden\" -DPROG_LIST=\"$(INT_DIR)/programs.txt\" \
		$(RTL_LIB_ARGS) -s tb_imem_to_gpio -o $@ $< $(SRAM_MODEL_SOURCES)

# The SPI top-level smoke test loads the assembler's hex images over SPI.
sim_int_pio_spi_top: imem_hex

$(SIM_OUTPUTS)/integration/sv/pio_spi_top.$(WAVEFORM_EXT).vvp: $(INT_DIR)/tb_pio_spi_top.sv $(RTL_LIB_SOURCES) $(SRAM_MODEL_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DFUNCTIONAL -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/integration/sv/pio_spi_top.$(WAVEFORM_EXT)\" \
		-DHEX_DIR=\"$(ASM_OUTPUTS)/generated\" \
		$(RTL_LIB_ARGS) -s tb_pio_spi_top -o $@ $< $(SRAM_MODEL_SOURCES)

# A top-level simulation compiles its testbench with the RTL library
# directories and the IHP SRAM functional model, like the integration tests.
# At run time it loads test/top/programs/<name>.hex (assembled from
# test/top/assembly/<name>.pio) and sends it to the chip over SPI.
$(TOP_SIM_TARGETS): sim_top_%: $(SIM_OUTPUTS)/top/sv/%.$(WAVEFORM_EXT).vvp $(TOP_DIR)/programs/%.hex
	vvp $< $(FST) +HEX=$(TOP_DIR)/programs/$*.hex

$(SIM_OUTPUTS)/top/sv/%.$(WAVEFORM_EXT).vvp: $(TOP_DIR)/tb_%.sv $(wildcard $(TOP_DIR)/*.svh) $(INT_DIR)/sm_tb_common.svh $(RTL_LIB_SOURCES) $(SRAM_MODEL_SOURCES)
	mkdir -p $(@D)
	iverilog -g2012 -DSV_TEST -DFUNCTIONAL -DTB_DUMPFILE=\"$(SIM_OUTPUTS)/top/sv/$*.$(WAVEFORM_EXT)\" \
		$(RTL_LIB_ARGS) -I$(TOP_DIR) -s tb_$* -o $@ $< $(SRAM_MODEL_SOURCES)

$(INT_COCOTB_TARGETS): cocotb_int_%:
	$(MAKE) --no-print-directory FLOW=cocotb INTEGRATION_NAME=$* sim
	test -f $(SIM_OUTPUTS)/integration/cocotb/$*/results.xml
	! grep -q failure $(SIM_OUTPUTS)/integration/cocotb/$*/results.xml

$(MODULE_COCOTB_TARGETS): cocotb_tb_%:
	$(MAKE) --no-print-directory FLOW=cocotb MODULE_NAME=$* sim
	test -f $(SIM_OUTPUTS)/modules/cocotb/$*/results.xml
	! grep -q failure $(SIM_OUTPUTS)/modules/cocotb/$*/results.xml

ifneq ($(MODULE_NAME),)

# A module cocotb run gets its own top level, Python test, and build directory.
SIM_BUILD = $(SIM_OUTPUTS)/modules/cocotb/$(MODULE_NAME)
VERILOG_SOURCES = $(SRC_DIR)/modules/$(MODULE_NAME).sv $(MODULE_DIR)/tb_$(MODULE_NAME).sv
TOPLEVEL = tb_$(MODULE_NAME)
COCOTB_TEST_MODULES = test_$(MODULE_NAME)
COCOTB_RESULTS_FILE = $(SIM_BUILD)/results.xml
COMPILE_ARGS += -DTB_DUMPFILE=\"$(SIM_BUILD)/tb.$(WAVEFORM_EXT)\"
export PYTHONPATH := $(MODULE_DIR):$(PYTHONPATH)

else ifneq ($(INTEGRATION_NAME),)

# An integration cocotb run: the testbench is the top level and the modules it
# uses come from the library directories.
SIM_BUILD = $(SIM_OUTPUTS)/integration/cocotb/$(INTEGRATION_NAME)
VERILOG_SOURCES = $(INT_DIR)/tb_$(INTEGRATION_NAME).sv
TOPLEVEL = tb_$(INTEGRATION_NAME)
COCOTB_TEST_MODULES = test_$(INTEGRATION_NAME)
COCOTB_RESULTS_FILE = $(SIM_BUILD)/results.xml
COMPILE_ARGS += $(RTL_LIB_ARGS)
COMPILE_ARGS += -DTB_DUMPFILE=\"$(SIM_BUILD)/tb.$(WAVEFORM_EXT)\"
export PYTHONPATH := $(INT_DIR):$(PYTHONPATH)

else

ifneq ($(GATES),yes)

# RTL simulation:
SIM_BUILD				= $(SIM_OUTPUTS)/rtl/cocotb
VERILOG_SOURCES += $(addprefix $(SRC_DIR)/,$(PROJECT_SOURCES))
VERILOG_SOURCES += $(SRAM_MODEL_SOURCES)
COMPILE_ARGS += -DFUNCTIONAL

else

# Gate level simulation:
SIM_BUILD				= $(SIM_OUTPUTS)/gl/cocotb
COMPILE_ARGS    += -DGL_TEST
COMPILE_ARGS    += -DFUNCTIONAL
COMPILE_ARGS    += -DSIM
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_io/verilog/sg13cmos5l_io.v
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v
# sg13cmos5l keeps the cells' UDP primitives in a separate file.
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_udp.v

# this gets copied in by the GDS action workflow
VERILOG_SOURCES += $(CURDIR)/gate_level_netlist.v
VERILOG_SOURCES += $(SRAM_MODEL_SOURCES)

endif

# Allow sharing configuration between design and testbench via `include`:
COMPILE_ARGS 		+= -I$(SRC_DIR)

# Include the testbench sources:
VERILOG_SOURCES += $(CURDIR)/tb.v
TOPLEVEL = tb
COCOTB_TEST_MODULES = test
COCOTB_RESULTS_FILE = $(SIM_BUILD)/results.xml

ifeq ($(FLOW),sv)
SIM_BUILD := $(patsubst %/cocotb,%/sv,$(SIM_BUILD))
endif

ifeq ($(GATES),yes)
# CI uploads the waveform from test/tb.fst (or tb.vcd).
COMPILE_ARGS += -DTB_DUMPFILE=\"$(CURDIR)/tb.$(WAVEFORM_EXT)\"
else
COMPILE_ARGS += -DTB_DUMPFILE=\"$(SIM_BUILD)/tb.$(WAVEFORM_EXT)\"
endif

endif

# Removes all simulation outputs. Double colon so cocotb's own clean rules
# (FLOW=cocotb) still run as well.
.PHONY: clean
clean::
	rm -rf $(SIM_OUTPUTS) results.xml tb.fst tb.vcd

ifeq ($(FLOW),sv)

# Compile the stimulus in tb.v only for the SystemVerilog flow.
SV_BUILD = $(SIM_BUILD)
SV_EXE = $(SV_BUILD)/sim.$(WAVEFORM_EXT).vvp

ifeq ($(GATES),yes)

# Gate-level: run only tb.v on the netlist. tb.v prints the pass line, or
# stops with $fatal. Write a JUnit results.xml for CI from the log (the pass
# case must not contain the word "failure": CI greps for it), and fail
# make on a failed test.
all: $(SV_EXE)
	rm -f results.xml
	vvp $(SV_EXE) $(FST) 2>&1 | tee $(SV_BUILD)/sim.log
	@if grep -q "SystemVerilog test passed" $(SV_BUILD)/sim.log; then \
	  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
	    '<testsuites><testsuite name="gl_test" tests="1">' \
	    '<testcase classname="tb" name="gl_reset_status"/>' \
	    '</testsuite></testsuites>' > results.xml; \
	else \
	  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
	    '<testsuites><testsuite name="gl_test" tests="1" failures="1">' \
	    '<testcase classname="tb" name="gl_reset_status"><failure message="tb.v did not pass; see sim.log"/></testcase>' \
	    '</testsuite></testsuites>' > results.xml; \
	  exit 1; \
	fi

else

all: $(MODULE_SIM_TARGETS) $(INT_SIM_TARGETS) $(TOP_SIM_TARGETS) $(SV_EXE)
	vvp $(SV_EXE) $(FST)

endif

$(SV_EXE): $(VERILOG_SOURCES)
	mkdir -p $(SV_BUILD)
	iverilog -g2012 -s $(TOPLEVEL) -o $@ -DSV_TEST $(COMPILE_ARGS) $(VERILOG_SOURCES)

else ifeq ($(FLOW),cocotb)

ifeq ($(MODULE_NAME)$(INTEGRATION_NAME),)
all: $(MODULE_COCOTB_TARGETS) $(INT_COCOTB_TARGETS) sim
else
all: sim
endif

# include cocotb's make rules to take care of the simulator setup
# Direct sim_tb_* and sim_int_* targets need only Icarus, so skip cocotb when
# those are the only requested goals.
ifeq ($(strip $(MAKECMDGOALS)),)
include $(shell cocotb-config --makefiles)/Makefile.sim
else ifneq ($(filter-out sim_tb_% sim_int_% sim_top_%,$(MAKECMDGOALS)),)
include $(shell cocotb-config --makefiles)/Makefile.sim
endif

else
$(error Unsupported FLOW '$(FLOW)'; use cocotb or sv)
endif
