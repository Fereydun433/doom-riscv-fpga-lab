// uart_tx.sv - 8N1 UART transmitter with a small input FIFO.
//
// Intended for doom_soc's console_valid/console_data byte stream. The CPU
// can produce bytes far faster than 115200 baud (~11.5 kB/s), so a FIFO is
// included; if it fills, further bytes are dropped and `overflow` latches.
// A top-level that must never lose console output can stall the CPU (hold
// mem_ready low on console writes) while `full` is high.
module uart_tx #(
    parameter int CLK_HZ     = 50_000_000,
    parameter int BAUD       = 115_200,
    parameter int FIFO_DEPTH = 256      // power of two; 256 x 8 = 1 BRAM18/M9K
) (
    input  logic       clk,
    input  logic       rst,
    input  logic       in_valid,
    input  logic [7:0] in_data,
    output logic       full,
    output logic       overflow,        // sticky until reset
    output logic       busy,            // shifting or FIFO not empty
    output logic       tx
);
    localparam int DIV = (CLK_HZ + BAUD / 2) / BAUD;      // rounded
    localparam int DW  = $clog2(DIV);
    localparam int AW  = $clog2(FIFO_DEPTH);

    logic [7:0]  fifo [0:FIFO_DEPTH-1];
    logic [AW:0] wr_ptr, rd_ptr;
    logic        empty;

    assign empty = wr_ptr == rd_ptr;
    assign full  = (wr_ptr[AW] != rd_ptr[AW]) && (wr_ptr[AW-1:0] == rd_ptr[AW-1:0]);

    always_ff @(posedge clk) begin
        if (rst) begin
            wr_ptr <= '0;
            overflow <= 1'b0;
        end else if (in_valid) begin
            if (full) begin
                overflow <= 1'b1;
            end else begin
                fifo[wr_ptr[AW-1:0]] <= in_data;
                wr_ptr <= wr_ptr + 1'b1;
            end
        end
    end

    logic [9:0]    shreg;               // {stop, data, start}
    logic [3:0]    bits_left;
    logic [DW-1:0] baud_cnt;

    always_ff @(posedge clk) begin
        if (rst) begin
            rd_ptr <= '0;
            shreg <= '1;
            bits_left <= '0;
            baud_cnt <= '0;
            tx <= 1'b1;
        end else if (bits_left == 4'd0) begin
            tx <= 1'b1;
            if (!empty) begin
                shreg <= {1'b1, fifo[rd_ptr[AW-1:0]], 1'b0};
                rd_ptr <= rd_ptr + 1'b1;
                bits_left <= 4'd10;
                baud_cnt <= '0;
            end
        end else begin
            tx <= shreg[0];
            if (int'(baud_cnt) == DIV - 1) begin
                baud_cnt <= '0;
                shreg <= {1'b1, shreg[9:1]};
                bits_left <= bits_left - 4'd1;
            end else begin
                baud_cnt <= baud_cnt + 1'b1;
            end
        end
    end

    assign busy = !empty || bits_left != 4'd0;
endmodule
