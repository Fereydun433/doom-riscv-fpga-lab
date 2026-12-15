// ps2_keyboard.sv - PS/2 pins -> DOOM key events (ps2_rx + ps2_doom_keys).
// Connect key_push/key_event straight to doom_soc. Same clock as doom_soc.
module ps2_keyboard #(
    parameter int CLK_HZ = 50_000_000
) (
    input  logic       clk,
    input  logic       rst,
    input  logic       ps2_clk,
    input  logic       ps2_data,
    output logic       key_push,
    output logic [8:0] key_event,       // {pressed, key[7:0]}
    output logic [7:0] last_code,       // raw scancode, handy for LEDs/debug
    output logic       frame_error
);
    logic code_valid;

    ps2_rx #(.CLK_HZ(CLK_HZ)) u_rx (
        .clk, .rst, .ps2_clk, .ps2_data,
        .code(last_code), .code_valid, .frame_error
    );

    ps2_doom_keys u_map (
        .clk, .rst, .code(last_code), .code_valid, .key_push, .key_event
    );
endmodule
