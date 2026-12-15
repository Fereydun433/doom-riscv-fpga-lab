.DEFAULT_GOAL := help
.RECIPEPREFIX := >

VERILATOR ?= verilator
RISCV_PREFIX ?= riscv64-unknown-elf-

COUNTER_BIN := build/obj_dir/Vtick_counter
COUNTER_SRC := $(abspath rtl/tick_counter.sv sim/tb_tick_counter.cpp)

CPU_BIN := build/riscv/obj_dir/Vhello_soc
CPU_SRC := $(abspath rtl/hello_soc.sv third_party/picorv32/picorv32.v sim/tb_hello_soc.cpp)

FW := build/riscv/hello
RUNTIME_SRC := firmware/runtime/memory.c firmware/runtime/test_memory.c
FW_FLAGS := -march=rv32i -mabi=ilp32 -mno-relax -msmall-data-limit=0
FW_FLAGS += -ffreestanding -fno-builtin -Wall -Wextra -O0 -g

.PHONY: help doctor sim sim-riscv sim-ram
.DELETE_ON_ERROR:

help:
>@echo "make sim: run the counter"
>@echo "make sim-riscv: build and run Hello RISC-V"
>@echo "make sim-ram: run the reserved RAM address test and integration checks"
>@echo "make doctor: show tool versions"
>@echo "make sim-doom WAD=path FRAMES=n: run DOOM on the simulated SoC"
>@echo "make doom-fw-board: DOOM firmware for the DE1-SoC (WAD in SDRAM)"
>@echo "make doom-wad-image WAD=path: WAD image for the JTAG loader"
>@echo "make sim-doom-board FRAMES=n [MEM_WAIT=10 CACHE_LINES=0]: board firmware in simulation"

doctor:
>$(VERILATOR) --version
>$(RISCV_PREFIX)gcc --version
>g++ --version
>python3 --version
>git --version

$(COUNTER_BIN): $(COUNTER_SRC) Makefile
>mkdir -p build
>$(VERILATOR) -Wall --cc --exe --build --trace --top-module tick_counter --Mdir build/obj_dir -CFLAGS "-std=c++17" $(COUNTER_SRC)

sim: $(COUNTER_BIN)
>./$(COUNTER_BIN)

$(FW).elf: firmware/hello/main.c firmware/hello/start.S firmware/hello/link.ld $(RUNTIME_SRC) firmware/runtime/memory.h Makefile
>mkdir -p build/riscv
>$(RISCV_PREFIX)gcc $(FW_FLAGS) -nostdlib -Wl,--build-id=none -T firmware/hello/link.ld firmware/hello/start.S firmware/hello/main.c $(RUNTIME_SRC) -o $@

$(FW).bin: $(FW).elf
>$(RISCV_PREFIX)objcopy -O binary $< $@

$(FW).hex: $(FW).bin scripts/bin2hex.py
>python3 scripts/bin2hex.py $< $@

$(CPU_BIN): $(CPU_SRC) sim/picorv32.vlt Makefile
>mkdir -p build/riscv
>$(VERILATOR) -Wall --cc --exe --build --trace --timescale-override 1ns/1ns --top-module hello_soc --Mdir build/riscv/obj_dir -CFLAGS "-std=c++17" $(abspath sim/picorv32.vlt) $(CPU_SRC)

sim-riscv: $(FW).hex $(CPU_BIN)
>./$(CPU_BIN)

RAM_FW := build/riscv/ram_test

$(RAM_FW).elf: firmware/hello/main.c firmware/hello/start.S firmware/hello/link_ram_test.ld $(RUNTIME_SRC) firmware/runtime/memory.h Makefile
>mkdir -p build/riscv
>$(RISCV_PREFIX)gcc $(FW_FLAGS) -DRAM_ADDRESS_TEST -nostdlib -Wl,--build-id=none -T firmware/hello/link_ram_test.ld firmware/hello/start.S firmware/hello/main.c $(RUNTIME_SRC) -o $@

$(RAM_FW).bin: $(RAM_FW).elf
>$(RISCV_PREFIX)objcopy -O binary $< $@

$(RAM_FW).hex: $(RAM_FW).bin scripts/bin2hex.py
>python3 scripts/bin2hex.py $< $@

sim-ram: $(RAM_FW).hex $(CPU_BIN)
>./$(CPU_BIN) +ram-test +firmware=$(RAM_FW).hex

# ---------------------------------------------------------------------------
# DOOM on the simulated PicoRV32 SoC (rtl/doom_soc.sv)
# ---------------------------------------------------------------------------

DOOM_DIR := build/doom
DOOM_FW := $(DOOM_DIR)/doom
DOOM_SIM := $(DOOM_DIR)/obj_dir/Vdoom_soc
DG_DIR := third_party/doomgeneric/doomgeneric

WAD ?= build/wad/freedoom1.wad
FRAMES ?= 1
SAVE_EVERY ?= 1
KEYS ?=
SIM_ARGS ?=

DG_SRC_NAMES := dummy am_map doomdef doomstat dstrings d_event d_items d_iwad \
    d_loop d_main d_mode d_net f_finale f_wipe g_game hu_lib hu_stuff info \
    i_cdmus i_endoom i_joystick i_scale i_sound i_system i_timer memio m_argv \
    m_bbox m_cheat m_config m_controls m_fixed m_menu m_misc m_random p_ceilng \
    p_doors p_enemy p_floor p_inter p_lights p_map p_maputl p_mobj p_plats \
    p_pspr p_saveg p_setup p_sight p_spec p_switch p_telept p_tick p_user \
    r_bsp r_data r_draw r_main r_plane r_segs r_sky r_things sha1 sounds \
    statdump st_lib st_stuff s_sound tables v_video wi_stuff w_checksum w_file \
    w_main w_wad z_zone i_input i_video doomgeneric
DG_OBJS := $(addprefix $(DOOM_DIR)/dg/,$(addsuffix .o,$(DG_SRC_NAMES)))
DOOM_PORT_SRC := firmware/doom/doomgeneric_rvsoc.c firmware/doom/syscalls.c \
    firmware/doom/w_file_rvsoc.c firmware/doom/fastmem.c
DOOM_PORT_OBJS := $(DOOM_PORT_SRC:firmware/doom/%.c=$(DOOM_DIR)/port/%.o)

DOOM_ARCH := -march=rv32im -mabi=ilp32
DOOM_CFLAGS := $(DOOM_ARCH) --specs=picolibc.specs -O2 -g \
    -ffunction-sections -fdata-sections \
    -DDOOMGENERIC_RESX=320 -DDOOMGENERIC_RESY=200 \
    -DNORMALUNIX -DLINUX -D_DEFAULT_SOURCE \
    -I$(DG_DIR) -Ifirmware/doom
DG_CFLAGS := $(DOOM_CFLAGS) -w
# Memory layout (code, RAM, stack size) is set in the linker script.
DOOM_LDFLAGS := $(DOOM_ARCH) --specs=picolibc.specs -Wl,--gc-sections

.PHONY: doom-fw sim-doom doom-png

$(DOOM_DIR)/dg/%.o: $(DG_DIR)/%.c Makefile
>@mkdir -p $(dir $@)
>$(RISCV_PREFIX)gcc $(DG_CFLAGS) -c $< -o $@

$(DOOM_DIR)/port/%.o: firmware/doom/%.c firmware/doom/soc.h Makefile
>@mkdir -p $(dir $@)
>$(RISCV_PREFIX)gcc $(DOOM_CFLAGS) -Wall -Wextra -Wno-unused-parameter -c $< -o $@

$(DOOM_FW).elf: $(DG_OBJS) $(DOOM_PORT_OBJS) firmware/doom/doom_sim.ld
>$(RISCV_PREFIX)gcc $(DOOM_LDFLAGS) -T firmware/doom/doom_sim.ld -Wl,-Map=$(DOOM_FW).map $(filter %.o,$^) -o $@
>$(RISCV_PREFIX)size $@

$(DOOM_FW).bin: $(DOOM_FW).elf
>$(RISCV_PREFIX)objcopy -O binary $< $@

doom-fw: $(DOOM_FW).bin

DOOM_SIM_SRC := $(abspath rtl/doom_soc.sv rtl/cache.sv third_party/picorv32/picorv32.v sim/tb_doom_soc.cpp)

$(DOOM_SIM): $(DOOM_SIM_SRC) sim/picorv32.vlt Makefile
>mkdir -p $(DOOM_DIR)
>$(VERILATOR) -Wall -Wno-fatal -O3 --x-assign fast --x-initial fast --cc --exe --build --trace --timescale-override 1ns/1ns --top-module doom_soc --Mdir $(DOOM_DIR)/obj_dir -CFLAGS "-std=c++17 -O2" $(abspath sim/picorv32.vlt) $(DOOM_SIM_SRC)

sim-doom: $(DOOM_FW).bin $(DOOM_SIM)
>./$(DOOM_SIM) +firmware=$(DOOM_FW).bin +wad=$(WAD) +frames=$(FRAMES) +save-every=$(SAVE_EVERY) +out=$(DOOM_DIR) $(if $(KEYS),+keys=$(KEYS)) $(SIM_ARGS)

doom-png:
>python3 scripts/frame_to_png.py $(DOOM_DIR)/frame_*.ppm

$(DOOM_DIR)/port/fastmem.o: firmware/doom/fastmem.c Makefile
>@mkdir -p $(dir $@)
>$(RISCV_PREFIX)gcc $(DOOM_CFLAGS) -Wall -Wextra -fno-builtin -fno-tree-loop-distribute-patterns -c $< -o $@

# ---------------------------------------------------------------------------
# DE1-SoC board firmware and its simulation (64 MiB RAM, WAD in memory)
# ---------------------------------------------------------------------------
#
# make doom-fw-board      build/doom-board/doom.{elf,bin} with -DSOC_MEMDISK
# make doom-wad-image     build/doom-board/wad.img for the JTAG loader
# make sim-doom-board     run it on doom_soc with 64 MiB RAM and SDRAM-like
#                         wait states (MEM_WAIT, CACHE_LINES select the
#                         Verilator build, each in its own obj dir)

BOARD_DIR := build/doom-board
BOARD_FW := $(BOARD_DIR)/doom
BOARD_IMG := $(BOARD_DIR)/wad.img
BOARD_PORT_OBJS := $(DOOM_PORT_SRC:firmware/doom/%.c=$(BOARD_DIR)/port/%.o)

MEM_WAIT ?= 10
CACHE_LINES ?= 0
CACHE_LINE_WORDS ?= 8
BOARD_SIM_DIR := $(BOARD_DIR)/obj_w$(MEM_WAIT)_c$(CACHE_LINES)x$(CACHE_LINE_WORDS)
BOARD_SIM := $(BOARD_SIM_DIR)/Vdoom_soc

.PHONY: doom-fw-board doom-wad-image sim-doom-board

$(BOARD_DIR)/port/%.o: firmware/doom/%.c firmware/doom/soc.h Makefile
>@mkdir -p $(dir $@)
>$(RISCV_PREFIX)gcc $(DOOM_CFLAGS) -DSOC_MEMDISK -Wall -Wextra -Wno-unused-parameter -c $< -o $@

$(BOARD_DIR)/port/fastmem.o: firmware/doom/fastmem.c Makefile
>@mkdir -p $(dir $@)
>$(RISCV_PREFIX)gcc $(DOOM_CFLAGS) -DSOC_MEMDISK -Wall -Wextra -fno-builtin -fno-tree-loop-distribute-patterns -c $< -o $@

$(BOARD_FW).elf: $(DG_OBJS) $(BOARD_PORT_OBJS) firmware/doom/doom_board.ld
>$(RISCV_PREFIX)gcc $(DOOM_LDFLAGS) -T firmware/doom/doom_board.ld -Wl,-Map=$(BOARD_FW).map $(filter %.o,$^) -o $@
>$(RISCV_PREFIX)size $@

$(BOARD_FW).bin: $(BOARD_FW).elf
>$(RISCV_PREFIX)objcopy -O binary $< $@

doom-fw-board: $(BOARD_FW).bin

$(BOARD_IMG): $(WAD) scripts/make_wad_image.py
>@mkdir -p $(dir $@)
>python3 scripts/make_wad_image.py $(WAD) $@

doom-wad-image: $(BOARD_IMG)

$(BOARD_SIM): $(DOOM_SIM_SRC) sim/picorv32.vlt Makefile
>mkdir -p $(BOARD_SIM_DIR)
>$(VERILATOR) -Wall -Wno-fatal -O3 --x-assign fast --x-initial fast --cc --exe --build --trace --timescale-override 1ns/1ns --top-module doom_soc -GRAM_WORDS=16777216 -GMEM_WAIT=$(MEM_WAIT) -GCACHE_LINES=$(CACHE_LINES) -GCACHE_LINE_WORDS=$(CACHE_LINE_WORDS) --Mdir $(BOARD_SIM_DIR) -CFLAGS "-std=c++17 -O2" $(abspath sim/picorv32.vlt) $(DOOM_SIM_SRC)

sim-doom-board: $(BOARD_FW).bin $(BOARD_IMG) $(BOARD_SIM)
>./$(BOARD_SIM) +firmware=$(BOARD_FW).bin +memdisk-wad=$(BOARD_IMG) +frames=$(FRAMES) +save-every=$(SAVE_EVERY) +out=$(BOARD_DIR) $(if $(KEYS),+keys=$(KEYS)) $(SIM_ARGS)
