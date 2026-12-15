# rtl/board/board.mk - lint + Verilator testbenches for the board I/O blocks.
# Run from the repository root:
#   make -f rtl/board/board.mk sim-board     # lint and run all testbenches
#   make -f rtl/board/board.mk sim-sdram     # SDRAM controller testbench only
#   make -f rtl/board/board.mk lint-board    # verilator -Wall --lint-only only
VERILATOR ?= verilator
BOARD_DIR := rtl/board
BOARD_SIM := sim/board
BOARD_OUT := build/board
VFLAGS    := -Wall --cc --exe --build -O2 -CFLAGS "-std=c++17 -O2"

BOARD_RTL := $(BOARD_DIR)/vga_scanout.sv $(BOARD_DIR)/fb_dualport.sv \
             $(BOARD_DIR)/xrgb_pack.sv $(BOARD_DIR)/ps2_rx.sv \
             $(BOARD_DIR)/ps2_doom_keys.sv $(BOARD_DIR)/ps2_keyboard.sv \
             $(BOARD_DIR)/uart_tx.sv $(BOARD_DIR)/sdram_ctrl.sv

BOARD_TESTS := vga fb ps2 uart sdram

.PHONY: sim-board lint-board sim-sdram $(addprefix sim-board-,$(BOARD_TESTS))

sim-board: lint-board $(addprefix sim-board-,$(BOARD_TESTS))

lint-board:
	$(VERILATOR) -Wall --lint-only --top-module vga_scanout $(BOARD_DIR)/vga_scanout.sv
	$(VERILATOR) -Wall --lint-only --top-module vga_scanout -GPIX_W=16 -GBPC=8 $(BOARD_DIR)/vga_scanout.sv
	$(VERILATOR) -Wall --lint-only --top-module tb_fb_top $(BOARD_DIR)/fb_dualport.sv $(BOARD_DIR)/xrgb_pack.sv $(BOARD_SIM)/tb_fb_top.sv
	$(VERILATOR) -Wall --lint-only --top-module ps2_keyboard $(BOARD_DIR)/ps2_rx.sv $(BOARD_DIR)/ps2_doom_keys.sv $(BOARD_DIR)/ps2_keyboard.sv
	$(VERILATOR) -Wall --lint-only --top-module uart_tx $(BOARD_DIR)/uart_tx.sv
	$(VERILATOR) -Wall --lint-only --top-module sdram_ctrl $(BOARD_DIR)/sdram_ctrl.sv
	$(VERILATOR) -Wall --lint-only --top-module sdram_ctrl -GCAS_LATENCY=3 -GCLK_HZ=100000000 $(BOARD_DIR)/sdram_ctrl.sv
	@echo "PASS: lint-board (verilator -Wall, no warnings)"

$(BOARD_OUT)/vga/Vvga_scanout: $(BOARD_DIR)/vga_scanout.sv $(BOARD_SIM)/tb_vga.cpp
	mkdir -p $(dir $@)
	$(VERILATOR) $(VFLAGS) --top-module vga_scanout --Mdir $(BOARD_OUT)/vga $(abspath $^)

$(BOARD_OUT)/fb/Vtb_fb_top: $(BOARD_DIR)/fb_dualport.sv $(BOARD_DIR)/xrgb_pack.sv $(BOARD_SIM)/tb_fb_top.sv $(BOARD_SIM)/tb_fb.cpp
	mkdir -p $(dir $@)
	$(VERILATOR) $(VFLAGS) --top-module tb_fb_top --Mdir $(BOARD_OUT)/fb $(abspath $^)

$(BOARD_OUT)/ps2/Vps2_keyboard: $(BOARD_DIR)/ps2_rx.sv $(BOARD_DIR)/ps2_doom_keys.sv $(BOARD_DIR)/ps2_keyboard.sv $(BOARD_SIM)/tb_ps2.cpp
	mkdir -p $(dir $@)
	$(VERILATOR) $(VFLAGS) --top-module ps2_keyboard --Mdir $(BOARD_OUT)/ps2 $(abspath $^)

$(BOARD_OUT)/uart/Vuart_tx: $(BOARD_DIR)/uart_tx.sv $(BOARD_SIM)/tb_uart.cpp
	mkdir -p $(dir $@)
	$(VERILATOR) $(VFLAGS) --top-module uart_tx --Mdir $(BOARD_OUT)/uart $(abspath $^)

$(BOARD_OUT)/sdram/Vsdram_ctrl: $(BOARD_DIR)/sdram_ctrl.sv $(BOARD_SIM)/tb_sdram.cpp $(BOARD_SIM)/sdram_model.h
	mkdir -p $(dir $@)
	$(VERILATOR) $(VFLAGS) --top-module sdram_ctrl --Mdir $(BOARD_OUT)/sdram $(abspath $(filter-out %.h,$^))

sim-board-vga: $(BOARD_OUT)/vga/Vvga_scanout
	./$<
sim-board-fb: $(BOARD_OUT)/fb/Vtb_fb_top
	./$<
sim-board-ps2: $(BOARD_OUT)/ps2/Vps2_keyboard
	./$<
sim-board-uart: $(BOARD_OUT)/uart/Vuart_tx
	./$<
sim-board-sdram: $(BOARD_OUT)/sdram/Vsdram_ctrl
	./$<
sim-sdram: sim-board-sdram
