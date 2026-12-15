# quartus_stp_mock.tcl - run scripts/de1soc/load.tcl without Quartus.
#
#   tclsh quartus_stp_mock.tcl <scan-log> <load.tcl> <load.tcl args...>
#
# Provides the ::quartus::jtag commands load.tcl uses, backed by a small
# Tcl model of rtl/board/de1soc/jtag_loader.sv, and records every virtual
# IR/DR scan to <scan-log>:
#   IR <value>
#   DR <length> <hex shifted in> <hex returned>     (returned: "-" if none)
# sim/board/tb_de1soc.cpp (+replay=<scan-log>) replays the log through the
# RTL and checks that the RTL returns the same values as this model.
#
# Like the real command, device_virtual_dr_shift rejects a value string
# whose length does not match -length.

set log_path [lindex $argv 0]
set script   [lindex $argv 1]
set quartus(args) [lrange $argv 2 end]
set ::scanlog [open $log_path w]
namespace eval ::mock {}

set ::mock::ir 0
set ::mock::addr 0
set ::mock::hold 1
set ::mock::words 0
set ::mock::read_word 0
set ::mock::locked 0
array set ::mock::mem {}
set ::mock::max_dr_bits 32768     ;# pretend 4 KiB limit, to exercise the halving

proc get_hardware_names {} { return [list "DE-SoC \[USB-1\]"] }
proc get_device_names {args} {
    return [list "@1: SOCVHPS (0x4BA00477)" "@2: 5CSEBA6(.|ES)/5CSEMA6/.. (0x02D020DD)"]
}
proc open_device {args} {}
proc close_device {} {}
proc device_lock {args} { set ::mock::locked 1 }
proc device_unlock {} { set ::mock::locked 0 }

proc opt {args_list name {default ""}} {
    set i [lsearch -exact $args_list $name]
    if {$i < 0} { return $default }
    return [lindex $args_list [expr {$i + 1}]]
}

proc device_virtual_ir_shift {args} {
    if {!$::mock::locked} { error "device not locked" }
    set ::mock::ir [opt $args -ir_value]
    puts $::scanlog "IR $::mock::ir"
}

proc status_word {} {
    # init_done, grant (= hold), cpu_running (= !hold)
    set f [expr {1 | ($::mock::hold ? 2 : 0) | ($::mock::hold ? 0 : 16)}]
    return [expr {(($::mock::words & 0xFFFFFF) << 8) | $f}]
}

proc device_virtual_dr_shift {args} {
    if {!$::mock::locked} { error "device not locked" }
    set len [opt $args -length]
    set hex [opt $args -dr_value]
    if {[lsearch -exact $args -value_in_hex] < 0} { error "mock supports hex only" }
    if {[string length $hex] * 4 != $len} {
        error "value string length does not match -length"
    }
    if {$len > $::mock::max_dr_bits} { error "mock: DR length $len too long" }
    set no_cap [expr {[lsearch -exact $args -no_captured_dr_value] >= 0}]

    # Captured value (only the low 32 bits are modelled).
    switch -- $::mock::ir {
        1 { set cap 0x4A4C4431 }
        4 { set cap $::mock::read_word }
        6 { set cap [status_word] }
        default { set cap 0 }
    }

    # Words shifted in, LSB first: the last 8 hex digits are word 0.
    set nwords [expr {$len / 32}]
    set n [string length $hex]
    if {$::mock::ir == 3} {
        for {set w 0} {$w < $nwords} {incr w} {
            set digits [string range $hex [expr {$n - 8 * ($w + 1)}] [expr {$n - 8 * $w - 1}]]
            if {$::mock::hold} {
                set ::mock::mem($::mock::addr) [expr {"0x$digits" + 0}]
                set ::mock::addr [expr {($::mock::addr + 4) & 0x03FFFFFC}]
                incr ::mock::words
            }
        }
    } elseif {$len == 32} {
        set v [expr {"0x$hex" + 0}]
        switch -- $::mock::ir {
            2 { set ::mock::addr [expr {$v & 0x03FFFFFC}] }
            4 {
                if {$::mock::hold} {
                    set ::mock::read_word [expr {[info exists ::mock::mem($::mock::addr)] ? $::mock::mem($::mock::addr) : 0}]
                    set ::mock::addr [expr {($::mock::addr + 4) & 0x03FFFFFC}]
                }
            }
            5 {
                set ::mock::hold [expr {$v & 1}]
                if {$v & 2} { set ::mock::words 0 }
            }
        }
    }

    set caphex [format %08X $cap]
    if {$len > 32} { set caphex "[string repeat 0 [expr {$len / 4 - 8}]]$caphex" }
    if {$no_cap} {
        puts $::scanlog "DR $len $hex -"
        return ""
    }
    puts $::scanlog "DR $len $hex [string range $caphex end-7 end]"
    return $caphex
}

# load.tcl calls exit; close the log first.
rename exit real_exit
proc exit {{code 0}} {
    close $::scanlog
    real_exit $code
}

source $script
exit 0
