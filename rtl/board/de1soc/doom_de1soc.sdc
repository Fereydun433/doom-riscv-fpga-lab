# doom_de1soc.sdc - timing constraints for de1soc_top (DE1-SoC, Cyclone V).

#**************************************************************
# Clocks
#**************************************************************
# 50 MHz board oscillator: CPU, SDRAM controller, loader, PS/2, UART.
create_clock -name CLOCK_50 -period 20.000 [get_ports {CLOCK_50}]

# 25 MHz VGA pixel clock: register divider in de1soc_top (pix_clk).
create_generated_clock -name pix_clk -source [get_ports {CLOCK_50}] \
    -divide_by 2 [get_registers {pix_clk}]

# SDRAM clock: CLOCK_50 inverted through a DDIO output (altddio_out), so
# the SDRAM samples commands/data in the middle of each CLOCK_50 cycle.
create_generated_clock -name sdram_clk -source [get_ports {CLOCK_50}] \
    -invert [get_ports {DRAM_CLK}]

# JTAG (USB-Blaster II). Same values as Terasic's DE1_SOC_golden_top.sdc
# ("for enhancing USB BlasterII to be reliable, 25MHz").
create_clock -name {altera_reserved_tck} -period 40 {altera_reserved_tck}
set_input_delay  -clock altera_reserved_tck -clock_fall 3 [get_ports altera_reserved_tdi]
set_input_delay  -clock altera_reserved_tck -clock_fall 3 [get_ports altera_reserved_tms]
set_output_delay -clock altera_reserved_tck 3 [get_ports altera_reserved_tdo]

derive_clock_uncertainty

# The JTAG loader crosses TCK <-> CLOCK_50 with a toggle synchroniser and
# quasi-static data (see jtag_loader.sv).
set_clock_groups -asynchronous \
    -group [get_clocks {altera_reserved_tck}] \
    -group [get_clocks {CLOCK_50 pix_clk sdram_clk}]

#**************************************************************
# SDRAM I/O (IS42S16320D-7, CL = 2 at 50 MHz). Approximate:
#   tAC (CL2) <= 6.0 ns, tOH >= 2.7 ns, tIS 1.5 ns, tIH 0.8 ns,
#   board trace ~0.6 ns. Read data launched by sdram_clk (= CLOCK_50
#   falling edge) is captured by CLOCK_50 at the next rising edge;
#   commands launched at CLOCK_50 rising edge are sampled by the SDRAM
#   at sdram_clk rising (half a cycle later).
#**************************************************************
set_input_delay  -clock sdram_clk -max [expr 6.0 + 0.6] [get_ports {DRAM_DQ[*]}]
set_input_delay  -clock sdram_clk -min [expr 2.7 + 0.3] [get_ports {DRAM_DQ[*]}]

set sdram_outs [get_ports {DRAM_ADDR[*] DRAM_BA[*] DRAM_CS_N DRAM_RAS_N DRAM_CAS_N DRAM_WE_N DRAM_CKE DRAM_LDQM DRAM_UDQM DRAM_DQ[*]}]
set_output_delay -clock sdram_clk -max [expr 1.5 + 0.6] $sdram_outs
set_output_delay -clock sdram_clk -min [expr -0.8 + 0.3] $sdram_outs

# Default relationships are the intended ones: read data from sdram_clk
# rising (10 ns) to the next CLOCK_50 rising (20 ns); commands from
# CLOCK_50 rising (0 ns) to sdram_clk rising (10 ns).

#**************************************************************
# Asynchronous / slow I/O
#**************************************************************
# Buttons, switches and PS/2 go through synchronisers.
set_false_path -from [get_ports {KEY[*] SW[*] PS2_CLK PS2_DAT}]
# LEDs, 7-segment displays and the UART pin are static or slow.
set_false_path -to [get_ports {LEDR[*] HEX0[*] HEX1[*] HEX2[*] HEX3[*] HEX4[*] HEX5[*] GPIO_0[*]}]
# VGA DAC (ADV7123): RGB/sync change on pix_clk rising and are latched on
# VGA_CLK (= ~pix_clk) rising, 20 ns later; ample margin at 25 MHz.
set_false_path -to [get_ports {VGA_R[*] VGA_G[*] VGA_B[*] VGA_HS VGA_VS VGA_BLANK_N VGA_SYNC_N VGA_CLK}]
