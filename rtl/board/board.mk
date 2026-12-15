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


# ---------------------------------------------------------------------------
# DE1-SoC top level (rtl/board/de1soc), with the behavioural SDRAM model and
# an emulated Virtual JTAG loader:
#   make -f rtl/board/board.mk sim-de1soc    # lint + firmware + integration test
#   make -f rtl/board/board.mk lint-de1soc
#   make -f rtl/board/board.mk sim-de1soc-sdram    # with the real sdram_ctrl.sv
#   make -f rtl/board/board.mk sim-de1soc-loadtcl   # scripts/de1soc/load.tcl
#        under tclsh with a quartus_stp mock, scans replayed through the RTL
# ---------------------------------------------------------------------------
RISCV_PREFIX ?= riscv64-unknown-elf-
DE1_DIR  := $(BOARD_DIR)/de1soc
DE1_OUT  := $(BOARD_OUT)/de1soc
DE1_RTL  := third_party/picorv32/picorv32.v rtl/cache.sv rtl/doom_core.sv \
            $(DE1_DIR)/jtag_loader.sv $(DE1_DIR)/de1soc_top.sv \
            $(filter-out %/sdram_ctrl.sv,$(BOARD_RTL))
DE1_SIM_RTL := $(DE1_RTL) $(BOARD_SIM)/sdram_ctrl_stub.sv $(BOARD_SIM)/tb_de1soc_top.sv
DE1_SDRAM_RTL := $(DE1_RTL) $(BOARD_DIR)/sdram_ctrl.sv $(BOARD_SIM)/tb_de1soc_top.sv
DE1_FW   := $(DE1_OUT)/de1soc_hello
DE1_FW_FLAGS := -march=rv32im -mabi=ilp32 -mno-relax -msmall-data-limit=0 \
                -ffreestanding -fno-builtin -fno-tree-loop-distribute-patterns \
                -Wall -Wextra -O1 -nostdlib -Wl,--build-id=none

.PHONY: sim-de1soc lint-de1soc sim-de1soc-loadtcl sim-de1soc-sdram

lint-de1soc:
	$(VERILATOR) -Wall --lint-only --top-module de1soc_top $(abspath $(BOARD_SIM)/de1soc.vlt $(DE1_SIM_RTL))
	$(VERILATOR) -Wall --lint-only --top-module tb_de1soc_top -DVJTAG_DPI $(abspath $(BOARD_SIM)/de1soc.vlt $(DE1_SIM_RTL))
	if [ -f $(BOARD_DIR)/sdram_ctrl.sv ]; then $(VERILATOR) -Wall --lint-only --top-module de1soc_top $(abspath $(BOARD_SIM)/de1soc.vlt $(DE1_RTL) $(BOARD_DIR)/sdram_ctrl.sv); fi
	$(VERILATOR) -Wall --lint-only --top-module doom_core $(abspath $(BOARD_SIM)/de1soc.vlt third_party/picorv32/picorv32.v rtl/cache.sv rtl/doom_core.sv)
	@echo "PASS: lint-de1soc (verilator -Wall, no warnings)"

$(DE1_FW).elf: $(BOARD_SIM)/fw/de1soc_hello.c firmware/hello/start.S firmware/hello/link.ld
	mkdir -p $(dir $@)
	$(RISCV_PREFIX)gcc $(DE1_FW_FLAGS) -T firmware/hello/link.ld firmware/hello/start.S $(BOARD_SIM)/fw/de1soc_hello.c -o $@

$(DE1_FW).bin: $(DE1_FW).elf
	$(RISCV_PREFIX)objcopy -O binary $< $@

DE1_TB := $(DE1_OUT)/obj/Vtb_de1soc_top
DE1_TB_SDRAM := $(DE1_OUT)/obj_sdram/Vtb_de1soc_top

$(DE1_TB): $(DE1_SIM_RTL) $(BOARD_SIM)/de1soc.vlt $(BOARD_SIM)/tb_de1soc.cpp
	mkdir -p $(DE1_OUT)
	$(VERILATOR) $(VFLAGS) -DVJTAG_DPI --top-module tb_de1soc_top --Mdir $(DE1_OUT)/obj \
		$(abspath $(BOARD_SIM)/de1soc.vlt $(DE1_SIM_RTL) $(BOARD_SIM)/tb_de1soc.cpp)

# Same test with the real SDRAM controller and the C++ SDRAM model.
$(DE1_TB_SDRAM): $(DE1_SDRAM_RTL) $(BOARD_SIM)/de1soc.vlt $(BOARD_SIM)/tb_de1soc.cpp $(BOARD_SIM)/sdram_model.h
	mkdir -p $(DE1_OUT)
	$(VERILATOR) -Wall --cc --exe --build -O2 -CFLAGS "-std=c++17 -O2 -DREAL_SDRAM -I$(abspath $(BOARD_SIM))" \
		-DVJTAG_DPI --top-module tb_de1soc_top --Mdir $(DE1_OUT)/obj_sdram \
		$(abspath $(BOARD_SIM)/de1soc.vlt $(DE1_SDRAM_RTL) $(BOARD_SIM)/tb_de1soc.cpp)

sim-de1soc: lint-de1soc $(DE1_FW).bin $(DE1_TB)
	./$(DE1_TB) +firmware=$(DE1_FW).bin
	$(MAKE) -f rtl/board/board.mk sim-de1soc-loadtcl

TCLSH ?= tclsh
sim-de1soc-loadtcl: $(DE1_FW).bin $(DE1_TB)
	./$(DE1_TB) +write-wad=$(DE1_OUT)/test.wad
	$(TCLSH) $(BOARD_SIM)/quartus_stp_mock.tcl $(DE1_OUT)/load_scans.txt \
		scripts/de1soc/load.tcl $(DE1_FW).bin $(DE1_OUT)/test.wad
	./$(DE1_TB) +firmware=$(DE1_FW).bin +wad=$(DE1_OUT)/test.wad \
		+replay=$(DE1_OUT)/load_scans.txt

sim-de1soc-sdram: $(DE1_FW).bin $(DE1_TB_SDRAM)
	./$(DE1_TB_SDRAM) +firmware=$(DE1_FW).bin
