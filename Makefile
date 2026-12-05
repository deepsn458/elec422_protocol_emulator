TT_TOOL = ./tt/tt_tool.py

.PHONY: harden harden-config harden-warnings

harden:
	task docker:harden

tt:
	/ttsetup/copy_tt_support_tools.sh

harden-config: tt
	python $(TT_TOOL) --pdk ihp-sg13g2 --create-user-config

harden-warnings: tt
	python $(TT_TOOL) --pdk ihp-sg13g2 --print-warnings
