# load.tcl - load DOOM firmware and a WAD into the DE1-SoC SDRAM over JTAG.
#
#   quartus_stp -t load.tcl <firmware.bin> [<file.wad>] [options]
#
# Options:
#   -chunk <KiB>     data per DR scan (default 8; halved automatically if
#                    the JTAG server rejects the length)
#   -instance <n>    Virtual JTAG instance index (default 0)
#   -cable <text>    pick the programming cable whose name contains <text>
#   -norun           leave the CPU held in reset after loading
#   -noverify        skip the read-back checks
#   -list            list cables and devices, then exit
#
# The FPGA must already be programmed with doom_de1soc.sof. Protocol (see
# rtl/board/de1soc/jtag_loader.sv): virtual IR 1 ID, 2 ADDR, 3 WRITE
# (stream, auto-increment), 4 READ, 5 CTRL (bit0 hold CPU, bit1 clear),
# 6 STATUS ({words[23:0], flags[7:0]}).
#
# Memory layout written:
#   0x00000000  firmware.bin
#   0x02000000  "WAD0" magic (0x30444157), WAD size, 8 bytes 0
#   0x02000010  WAD data
#
# DR values: device_virtual_dr_shift takes a hex string; the value is
# shifted LSB first, so a little-endian byte stream maps to the hex of the
# byte-reversed chunk (first byte = rightmost two hex digits).

set IR_ID     1
set IR_ADDR   2
set IR_WRITE  3
set IR_READ   4
set IR_CTRL   5
set IR_STATUS 6

set WAD_BASE  0x02000000
set WAD_MAX   [expr {0x04000000 - 0x02000010}]
set FW_MAX    0x02000000

# ---------------------------------------------------------------- arguments
if {[info exists quartus(args)]} {
    set args $quartus(args)
} else {
    set args $argv
}

set fw_path ""
set wad_path ""
set chunk_kib 8
set inst 0
set cable_pat ""
set do_run 1
set do_verify 1
set do_list 0

for {set i 0} {$i < [llength $args]} {incr i} {
    set a [lindex $args $i]
    switch -- $a {
        -chunk    { incr i; set chunk_kib [lindex $args $i] }
        -instance { incr i; set inst [lindex $args $i] }
        -cable    { incr i; set cable_pat [lindex $args $i] }
        -norun    { set do_run 0 }
        -noverify { set do_verify 0 }
        -list     { set do_list 1 }
        default {
            if {$fw_path eq ""} {
                set fw_path $a
            } elseif {$wad_path eq ""} {
                set wad_path $a
            } else {
                puts "ERROR: unexpected argument '$a'"
                exit 2
            }
        }
    }
}

if {!$do_list && $fw_path eq ""} {
    puts "usage: quartus_stp -t load.tcl <firmware.bin> \[<file.wad>\] \[-chunk KiB\] \[-norun\] \[-noverify\] \[-list\]"
    exit 2
}

proc fail {msg} {
    puts "ERROR: $msg"
    catch {device_unlock}
    catch {close_device}
    exit 1
}

# ---------------------------------------------------------------- cable/device
set hw_list [get_hardware_names]
if {[llength $hw_list] == 0} {
    puts "ERROR: no JTAG cable found. Is the USB-Blaster II (USB Blaster port of the DE1-SoC) connected and the driver installed? Try 'jtagconfig'."
    exit 1
}

if {$do_list} {
    foreach hw $hw_list {
        puts "cable: $hw"
        foreach d [get_device_names -hardware_name $hw] {
            puts "    device: $d"
        }
    }
    exit 0
}

set hw ""
foreach h $hw_list {
    if {$cable_pat eq "" || [string first $cable_pat $h] >= 0} {
        set hw $h
        break
    }
}
if {$hw eq ""} {
    fail "no cable matches '$cable_pat' (found: $hw_list)"
}

# The DE1-SoC chain has the HPS (SOCVHPS) and the FPGA (5CSEMA5). Pick the
# FPGA.
set dev ""
foreach d [get_device_names -hardware_name $hw] {
    if {[string match -nocase "*5CS*" $d] || [string match -nocase "*5CE*" $d]} {
        set dev $d
        break
    }
}
if {$dev eq ""} {
    fail "no Cyclone V FPGA on cable '$hw' (devices: [get_device_names -hardware_name $hw])"
}
puts "cable : $hw"
puts "device: $dev"

open_device -hardware_name $hw -device_name $dev
if {[catch {device_lock -timeout 10000} err]} {
    catch {close_device}
    puts "ERROR: cannot lock the JTAG device ($err). Close the Programmer / Signal Tap and retry."
    exit 1
}

# ---------------------------------------------------------------- JTAG helpers
proc vir {v} {
    global inst
    device_virtual_ir_shift -instance_index $inst -ir_value $v -no_captured_ir_value
}

# 32-bit DR scan; returns the captured value as an integer.
proc vdr32 {value} {
    global inst
    set hex [device_virtual_dr_shift -instance_index $inst -length 32 \
                 -dr_value [format %08X [expr {$value & 0xFFFFFFFF}]] -value_in_hex]
    scan $hex %x v
    return $v
}

proc reg {ir value} {
    vir $ir
    return [vdr32 $value]
}

proc status {} {
    global IR_STATUS
    return [reg $IR_STATUS 0]
}

proc status_text {s} {
    set f [expr {$s & 0xFF}]
    set names {init_done grant overflow err_nohold cpu_running done bus_fault trap}
    set on {}
    for {set b 0} {$b < 8} {incr b} {
        if {$f & (1 << $b)} { lappend on [lindex $names $b] }
    }
    return [format "words=%d flags=0x%02X (%s)" [expr {$s >> 8}] $f [join $on " "]]
}

proc set_addr {a} {
    global IR_ADDR
    reg $IR_ADDR $a
}

# Shift one chunk of bytes (length multiple of 4) as a WRITE stream.
# The WRITE IR must already be selected.
proc shift_bytes {bytes} {
    global inst
    set n [string length $bytes]
    binary scan [string reverse $bytes] H* hex
    device_virtual_dr_shift -instance_index $inst -length [expr {$n * 8}] \
        -dr_value [string toupper $hex] -value_in_hex -no_captured_dr_value
}

proc pad4 {bytes} {
    set r [expr {[string length $bytes] % 4}]
    if {$r} {
        append bytes [string repeat "\0" [expr {4 - $r}]]
    }
    return $bytes
}

proc read_word {a} {
    global IR_READ
    set_addr $a
    reg $IR_READ 0          ;# starts the read of a
    after 1
    return [reg $IR_READ 0] ;# returns it
}

proc le32 {bytes off} {
    binary scan [string range $bytes $off [expr {$off + 3}]] i v
    return [expr {$v & 0xFFFFFFFF}]
}

# Stream a file (or a prefix string plus a file) to memory at addr.
# Returns the number of bytes written (padded to 4).
proc write_stream {addr prefix path label} {
    global IR_WRITE chunk_bytes
    set_addr $addr
    vir $IR_WRITE
    set total 0
    if {$prefix ne ""} {
        shift_bytes $prefix
        incr total [string length $prefix]
    }
    if {$path eq ""} { return $total }

    set size [file size $path]
    set f [open $path rb]
    fconfigure $f -translation binary
    set t0 [clock milliseconds]
    set next_report 0
    while {1} {
        set data [read $f $chunk_bytes]
        if {[string length $data] == 0} break
        set data [pad4 $data]
        shift_bytes $data
        incr total [string length $data]
        set done_b [expr {$total - [string length $prefix]}]
        if {$done_b >= $next_report || $done_b >= $size} {
            set ms [expr {max(1, [clock milliseconds] - $t0)}]
            puts -nonewline [format "\r  %s: %6.2f / %6.2f MiB  %4.0f KiB/s   " $label \
                [expr {$done_b / 1048576.0}] [expr {$size / 1048576.0}] \
                [expr {$done_b / 1.024 / $ms}]]
            flush stdout
            incr next_report 262144
        }
    }
    close $f
    set ms [expr {max(1, [clock milliseconds] - $t0)}]
    puts [format "\n  %s: %d bytes in %.1f s (%.0f KiB/s)" $label $size [expr {$ms / 1000.0}] \
        [expr {$size / 1.024 / $ms}]]
    return $total
}

# ---------------------------------------------------------------- checks
if {![file readable $fw_path]} { fail "cannot read firmware '$fw_path'" }
set fw_size [file size $fw_path]
if {$fw_size == 0 || $fw_size > $FW_MAX} { fail "firmware size $fw_size out of range (max 32 MiB)" }
set wad_size 0
if {$wad_path ne ""} {
    if {![file readable $wad_path]} { fail "cannot read WAD '$wad_path'" }
    set wad_size [file size $wad_path]
    if {$wad_size > $WAD_MAX} { fail "WAD is $wad_size bytes, max $WAD_MAX" }
}

set id [reg $IR_ID 0]
if {$id != 0x4A4C4431} {
    fail [format "loader ID 0x%08X, expected 0x4A4C4431 ('JLD1'). Is doom_de1soc.sof programmed? Wrong -instance?" $id]
}
puts "loader: JLD1 found"

# Hold the CPU, clear counters.
reg $IR_CTRL 3
after 10
set s [status]
puts "status: [status_text $s]"
if {!($s & 1)} { fail "SDRAM controller not initialised (init_done = 0). Press KEY0 / reprogram." }
if {!($s & 2)} { fail "loader did not get the memory bus (grant = 0)" }

# ---------------------------------------------------------------- chunk probe
# Find a DR length the JTAG server accepts and check the bit order end to
# end, using a scratch area just below the end of SDRAM.
set chunk_bytes [expr {$chunk_kib * 1024}]
set probe_addr 0x03FF0000
while {1} {
    set probe ""
    for {set i 0} {$i < $chunk_bytes / 4} {incr i} {
        append probe [binary format i [expr {($i * 0x9E3779B1 + 0x1234567) & 0xFFFFFFFF}]]
    }
    set_addr $probe_addr
    vir $IR_WRITE
    if {[catch {shift_bytes $probe} err]} {
        if {$chunk_bytes <= 256} { fail "DR scan failed even with 256 bytes: $err" }
        puts "note: $chunk_bytes-byte scan rejected ($err), halving"
        set chunk_bytes [expr {$chunk_bytes / 2}]
        continue
    }
    after 5
    set last [expr {$chunk_bytes - 4}]
    set ok 1
    foreach off [list 0 4 $last] {
        set got [read_word [expr {$probe_addr + $off}]]
        set exp [le32 $probe $off]
        if {$got != $exp} {
            puts [format "probe @+0x%X: got 0x%08X expected 0x%08X" $off $got $exp]
            set ok 0
        }
    }
    if {!$ok} { fail "JTAG write/read-back probe failed (bit order or SDRAM problem)" }
    break
}
puts "chunk : $chunk_bytes bytes per DR scan (probe write/read-back OK)"
reg $IR_CTRL 3      ;# clear the word counter again

# ---------------------------------------------------------------- load
set t_start [clock milliseconds]
set fw_written [write_stream 0x00000000 "" $fw_path "firmware"]
set words [expr {$fw_written / 4}]

if {$wad_path ne ""} {
    set hdr [binary format a4ix8 "WAD0" $wad_size]
    set wad_written [write_stream $WAD_BASE $hdr $wad_path "WAD"]
    incr words [expr {$wad_written / 4}]
} else {
    # No WAD: write an empty header so the firmware sees size 0.
    write_stream $WAD_BASE [binary format a4ix8 "NONE" 0] "" "header"
    incr words 4
}
puts [format "load  : %.1f s total" [expr {([clock milliseconds] - $t_start) / 1000.0}]]

after 20
set s [status]
puts "status: [status_text $s]"
if {($s >> 8) != ($words & 0xFFFFFF)} {
    fail [format "loader wrote %d words, expected %d (lost data: TCK too fast or SDRAM stalled?)" [expr {$s >> 8}] $words]
}
if {$s & 0x0C} { fail "loader reported overflow / write-without-hold" }

# ---------------------------------------------------------------- verify
if {$do_verify} {
    set errors 0
    set f [open $fw_path rb]
    fconfigure $f -translation binary
    set fw_data [pad4 [read $f]]
    close $f
    set offs [list 0 4 [expr {($fw_written / 2) & ~3}] [expr {$fw_written - 4}]]
    foreach off $offs {
        set got [read_word $off]
        set exp [le32 $fw_data $off]
        if {$got != $exp} {
            puts [format "verify firmware @0x%08X: got 0x%08X expected 0x%08X" $off $got $exp]
            incr errors
        }
    }
    unset fw_data
    if {$wad_path ne ""} {
        if {[read_word $WAD_BASE] != 0x30444157} { incr errors; puts "verify: WAD magic wrong" }
        if {[read_word [expr {$WAD_BASE + 4}]] != $wad_size} { incr errors; puts "verify: WAD size wrong" }
        set f [open $wad_path rb]
        fconfigure $f -translation binary
        foreach frac {0 0.25 0.5 0.75 1} {
            set off [expr {int(($wad_size - 4) * $frac) & ~3}]
            if {$off < 0} continue
            seek $f $off
            set exp [le32 [pad4 [read $f 4]] 0]
            set got [read_word [expr {$WAD_BASE + 16 + $off}]]
            if {$got != $exp} {
                puts [format "verify WAD @+0x%08X: got 0x%08X expected 0x%08X" $off $got $exp]
                incr errors
            }
        }
        close $f
    }
    if {$errors} { fail "$errors read-back mismatches" }
    puts "verify: OK"
}

# ---------------------------------------------------------------- run
if {$do_run} {
    reg $IR_CTRL 0
    after 10
    puts "run   : CPU released ([status_text [status]])"
} else {
    puts "run   : CPU left in reset (-norun); press KEY1 on the board to start"
}

device_unlock
close_device
exit 0
