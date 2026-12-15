// ps2_rx.sv - PS/2 device-to-host receiver (keyboard -> FPGA).
//
// ps2_clk / ps2_data are the raw (open-collector, pulled-up) pins. Both are
// synchronised with two flip-flops and then glitch-filtered: a line only
// changes state after FILTER consecutive identical samples. Data is sampled
// on the falling edge of the filtered clock. A frame is 11 bits:
// start(0), 8 data bits LSB first, odd parity, stop(1).
//
// A frame that stalls for longer than TIMEOUT_US is discarded, so a glitch
// or hot-plug cannot leave the receiver out of step.
module ps2_rx #(
    parameter int CLK_HZ     = 50_000_000,
    parameter int FILTER     = 8,       // samples; 8 @ 50 MHz = 160 ns
    parameter int TIMEOUT_US = 200      // PS/2 bit period is 60..100 us
) (
    input  logic       clk,
    input  logic       rst,             // synchronous, active high
    input  logic       ps2_clk,
    input  logic       ps2_data,
    output logic [7:0] code,            // received scancode byte
    output logic       code_valid,      // 1-cycle pulse
    output logic       frame_error      // 1-cycle pulse: bad start/parity/stop
);
    localparam int TIMEOUT_CYC = CLK_HZ / 1_000_000 * TIMEOUT_US;
    localparam int TW = $clog2(TIMEOUT_CYC + 1);
    localparam int FW = $clog2(FILTER + 1);

    // Two-flop synchronisers (start high: idle bus).
    logic [1:0] clk_sync, dat_sync;
    always_ff @(posedge clk) begin
        if (rst) begin
            clk_sync <= 2'b11;
            dat_sync <= 2'b11;
        end else begin
            clk_sync <= {clk_sync[0], ps2_clk};
            dat_sync <= {dat_sync[0], ps2_data};
        end
    end

    // Counter-based glitch filters.
    logic          clk_f, dat_f, clk_f_prev;
    logic [FW-1:0] clk_cnt, dat_cnt;
    always_ff @(posedge clk) begin
        if (rst) begin
            clk_f <= 1'b1;
            dat_f <= 1'b1;
            clk_f_prev <= 1'b1;
            clk_cnt <= '0;
            dat_cnt <= '0;
        end else begin
            clk_f_prev <= clk_f;
            if (clk_sync[1] == clk_f) begin
                clk_cnt <= '0;
            end else if (int'(clk_cnt) == FILTER - 1) begin
                clk_f <= clk_sync[1];
                clk_cnt <= '0;
            end else begin
                clk_cnt <= clk_cnt + 1'b1;
            end
            if (dat_sync[1] == dat_f) begin
                dat_cnt <= '0;
            end else if (int'(dat_cnt) == FILTER - 1) begin
                dat_f <= dat_sync[1];
                dat_cnt <= '0;
            end else begin
                dat_cnt <= dat_cnt + 1'b1;
            end
        end
    end

    wire fall = clk_f_prev && !clk_f;

    logic [3:0]    nbits;
    logic [8:0]    shreg;               // {parity, d7..d0}, shifted in from MSB
    logic [TW-1:0] idle;

    always_ff @(posedge clk) begin
        code_valid  <= 1'b0;
        frame_error <= 1'b0;
        if (rst) begin
            nbits <= '0;
            shreg <= '0;
            idle  <= '0;
            code  <= '0;
        end else if (fall) begin
            idle <= '0;
            if (nbits == 4'd0) begin
                // Start bit must be 0; otherwise stay idle.
                if (!dat_f)
                    nbits <= 4'd1;
            end else if (nbits == 4'd10) begin
                // Stop bit; shreg = {parity, d7..d0} after 9 shifts. Odd parity.
                nbits <= 4'd0;
                if (dat_f && (^shreg) == 1'b1) begin
                    code       <= shreg[7:0];
                    code_valid <= 1'b1;
                end else begin
                    frame_error <= 1'b1;
                end
            end else begin
                shreg <= {dat_f, shreg[8:1]};
                nbits <= nbits + 4'd1;
            end
        end else if (nbits != 4'd0) begin
            if (int'(idle) == TIMEOUT_CYC) begin
                nbits <= '0;
                idle  <= '0;
            end else begin
                idle <= idle + 1'b1;
            end
        end
    end
endmodule
