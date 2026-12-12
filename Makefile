TT_TOOL = ./tt/tt_tool.py
# On tt-support-tools' ihp-sg13cmos5l branch, --ihp selects ihp-sg13cmos5l
# (there is no --pdk option). Same flag TinyTapeout/tt-gds-action@ihp-cmos5l uses.
TT_ARGS = --ihp

.PHONY: harden harden-config harden-warnings tt

harden:
	task docker:harden

tt:
	/ttsetup/copy_tt_support_tools.sh

harden-config: tt
	python $(TT_TOOL) $(TT_ARGS) --create-user-config

harden-warnings: tt
	python $(TT_TOOL) $(TT_ARGS) --print-warnings
