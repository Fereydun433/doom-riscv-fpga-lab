// ps2_doom_keys.sv - PS/2 scancode set 2 -> DOOM key events.
//
// Consumes bytes from ps2_rx, handles the E0 (extended) and F0 (break)
// prefixes, skips the 8-byte Pause sequence (E1 ...), and emits
// {pressed, doomkey[7:0]} with a 1-cycle valid pulse. The output matches
// doom_soc's key_push / key_event[8:0] ports directly (same clock domain).
// Key values follow doomgeneric/doomkeys.h. Unmapped keys are dropped.
// Typematic repeats (make codes while held) are forwarded as further
// "pressed" events; DOOM ignores them for movement.
module ps2_doom_keys (
    input  logic       clk,
    input  logic       rst,
    input  logic [7:0] code,
    input  logic       code_valid,
    output logic       key_push,
    output logic [8:0] key_event        // {pressed, key[7:0]}
);
    // doomkeys.h values
    localparam logic [7:0] K_RIGHT  = 8'hAE;
    localparam logic [7:0] K_LEFT   = 8'hAC;
    localparam logic [7:0] K_UP     = 8'hAD;
    localparam logic [7:0] K_DOWN   = 8'hAF;
    localparam logic [7:0] K_STRL   = 8'hA0;
    localparam logic [7:0] K_STRR   = 8'hA1;
    localparam logic [7:0] K_USE    = 8'hA2;
    localparam logic [7:0] K_FIRE   = 8'hA3;
    localparam logic [7:0] K_ESC    = 8'd27;
    localparam logic [7:0] K_ENTER  = 8'd13;
    localparam logic [7:0] K_TAB    = 8'd9;
    localparam logic [7:0] K_BKSP   = 8'h7F;
    localparam logic [7:0] K_SHIFT  = 8'h80 + 8'h36;   // KEY_RSHIFT
    localparam logic [7:0] K_ALT    = 8'h80 + 8'h38;   // KEY_RALT / KEY_LALT
    localparam logic [7:0] K_MINUS  = 8'h2D;
    localparam logic [7:0] K_EQUALS = 8'h3D;

    function automatic logic [7:0] map(input logic ext, input logic [7:0] sc);
        if (ext) begin
            unique case (sc)
                8'h75:   map = K_UP;
                8'h72:   map = K_DOWN;
                8'h6B:   map = K_LEFT;
                8'h74:   map = K_RIGHT;
                8'h14:   map = K_FIRE;     // right ctrl
                8'h11:   map = K_ALT;      // right alt / AltGr
                8'h5A:   map = K_ENTER;    // keypad enter
                default: map = 8'h00;      // incl. E0 12 / E0 7C fake shifts
            endcase
        end else begin
            unique case (sc)
                8'h14:   map = K_FIRE;     // left ctrl
                8'h29:   map = K_USE;      // space
                8'h12:   map = K_SHIFT;    // left shift
                8'h59:   map = K_SHIFT;    // right shift
                8'h11:   map = K_ALT;      // left alt
                8'h5A:   map = K_ENTER;
                8'h76:   map = K_ESC;
                8'h0D:   map = K_TAB;
                8'h66:   map = K_BKSP;
                8'h35:   map = "y";
                8'h31:   map = "n";
                8'h16:   map = "1";
                8'h1E:   map = "2";
                8'h26:   map = "3";
                8'h25:   map = "4";
                8'h2E:   map = "5";
                8'h36:   map = "6";
                8'h3D:   map = "7";
                8'h41:   map = K_STRL;     // ,
                8'h49:   map = K_STRR;     // .
                8'h4E:   map = K_MINUS;
                8'h55:   map = K_EQUALS;
                // Keypad arrows (num lock off sends these without E0)
                8'h75:   map = K_UP;
                8'h72:   map = K_DOWN;
                8'h6B:   map = K_LEFT;
                8'h74:   map = K_RIGHT;
                default: map = 8'h00;
            endcase
        end
    endfunction

    logic       ext, brk;
    logic [2:0] skip;                   // bytes left of an E1 Pause sequence
    logic [7:0] key;

    assign key = map(ext, code);

    always_ff @(posedge clk) begin
        key_push <= 1'b0;
        if (rst) begin
            ext <= 1'b0;
            brk <= 1'b0;
            skip <= '0;
            key_event <= '0;
        end else if (code_valid) begin
            if (skip != 3'd0) begin
                skip <= skip - 3'd1;
            end else if (code == 8'hE1) begin
                skip <= 3'd7;           // E1 14 77 E1 F0 14 F0 77
                ext <= 1'b0;
                brk <= 1'b0;
            end else if (code == 8'hE0) begin
                ext <= 1'b1;
            end else if (code == 8'hF0) begin
                brk <= 1'b1;
            end else if (code == 8'hAA || code == 8'hFA || code == 8'hEE ||
                         code == 8'hFC || code == 8'hFE || code == 8'h00 ||
                         code == 8'hFF) begin
                // BAT OK / ACK / echo / errors: not key data.
                ext <= 1'b0;
                brk <= 1'b0;
            end else begin
                ext <= 1'b0;
                brk <= 1'b0;
                if (key != 8'h00) begin
                    key_event <= {~brk, key};
                    key_push  <= 1'b1;
                end
            end
        end
    end
endmodule
