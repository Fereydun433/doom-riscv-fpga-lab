// Direct-mapped, write-through, no-write-allocate cache for PicoRV32.
//
// Sits between the CPU's native memory interface (c_*) and a slower
// word-wide memory port (m_*), e.g. an SDRAM controller. Instructions and
// data share one cache.
//
//   Read hit:   c_ready one cycle after c_valid (same as on-chip RAM).
//   Read miss:  the whole line is fetched (LINE_WORDS reads; m_burst is
//               set on all but the first so a burst-capable memory can
//               stream them), then the requested word is returned.
//   Write:      always written through to memory; a hit also updates the
//               cached word. Misses do not allocate a line.
//   invalidate: clears every valid bit in one cycle. Use it when memory
//               is changed behind the cache's back (DMA).
//
// The data and tag arrays have one synchronous read port and one write
// port, so they map to FPGA block RAM. Valid bits are flip-flops so they
// can be reset and cleared at once.
module cache #(
    parameter int LINES = 256,          // number of lines (power of two)
    parameter int LINE_WORDS = 8        // 32-bit words per line (power of two)
) (
    input  logic        clk,
    input  logic        resetn,
    input  logic        invalidate,

    input  logic        c_valid,
    input  logic [31:0] c_addr,
    input  logic [31:0] c_wdata,
    input  logic [3:0]  c_wstrb,
    output logic        c_ready,
    output logic [31:0] c_rdata,

    output logic        m_valid,
    output logic        m_burst,
    output logic [31:0] m_addr,
    output logic [31:0] m_wdata,
    output logic [3:0]  m_wstrb,
    input  logic        m_ready,
    input  logic [31:0] m_rdata
);

    localparam int OFF_BITS = $clog2(LINE_WORDS);
    localparam int IDX_BITS = $clog2(LINES);
    localparam int TAG_BITS = 30 - OFF_BITS - IDX_BITS;

    typedef enum logic [2:0] {
        S_IDLE,     // wait for a request
        S_LOOKUP,   // tag and data arrays hold the entry for c_addr
        S_FILL,     // fetching a line after a read miss
        S_RESP,     // returning the word captured during the fill
        S_WRITE     // write-through to memory
    } state_t;

    state_t state;

    wire [OFF_BITS-1:0] c_off = c_addr[2 +: OFF_BITS];
    wire [IDX_BITS-1:0] c_idx = c_addr[2 + OFF_BITS +: IDX_BITS];
    wire [TAG_BITS-1:0] c_tag = c_addr[31 -: TAG_BITS];
    wire                c_write = c_wstrb != 4'b0000;

    logic [31:0]         data_mem [0:LINES*LINE_WORDS-1];
    logic [TAG_BITS-1:0] tag_mem  [0:LINES-1];
    logic [LINES-1:0]    valid_bits;

    logic [31:0]         data_q;
    logic [TAG_BITS-1:0] tag_q;
    logic                valid_q;

    logic [OFF_BITS-1:0] fill_cnt;
    logic [31:0]         resp_q;

    // Array write port, driven by the state machine below.
    logic                         data_we;
    logic [IDX_BITS+OFF_BITS-1:0] data_waddr;
    logic [31:0]                  data_wdata;
    logic                         tag_we;

    // Synchronous read ports, addressed by the current request every cycle,
    // and the write ports. No reset, so both map to block RAM.
    always_ff @(posedge clk) begin
        data_q  <= data_mem[{c_idx, c_off}];
        tag_q   <= tag_mem[c_idx];
        valid_q <= valid_bits[c_idx];

        if (data_we)
            data_mem[data_waddr] <= data_wdata;
        if (tag_we)
            tag_mem[c_idx] <= c_tag;
    end

    wire hit = valid_q && tag_q == c_tag;

    // Write data merged into the cached word for a write hit.
    logic [31:0] merged;
    always_comb begin
        for (int lane = 0; lane < 4; lane++)
            merged[lane*8 +: 8] = c_wstrb[lane] ? c_wdata[lane*8 +: 8]
                                                : data_q[lane*8 +: 8];
    end

    always_comb begin
        c_ready = 1'b0;
        c_rdata = data_q;
        unique case (state)
            S_LOOKUP: c_ready = !c_write && hit;
            S_RESP: begin
                c_ready = 1'b1;
                c_rdata = resp_q;
            end
            S_WRITE: c_ready = m_ready;
            default: ;
        endcase
    end

    wire fill_last = fill_cnt == OFF_BITS'(LINE_WORDS - 1);

    always_comb begin
        data_we    = 1'b0;
        data_waddr = {c_idx, c_off};
        data_wdata = merged;
        tag_we     = 1'b0;
        if (state == S_LOOKUP && c_write && hit) begin
            data_we = 1'b1;
        end
        else if (state == S_FILL && m_ready) begin
            data_we    = 1'b1;
            data_waddr = {c_idx, fill_cnt};
            data_wdata = m_rdata;
            tag_we     = fill_last;
        end
    end

    assign m_valid = state == S_FILL || state == S_WRITE;
    assign m_burst = state == S_FILL && fill_cnt != '0;
    assign m_addr  = state == S_FILL ? {c_addr[31:2 + OFF_BITS], fill_cnt, 2'b00}
                                     : c_addr;
    assign m_wdata = c_wdata;
    assign m_wstrb = state == S_WRITE ? c_wstrb : 4'b0000;

    always_ff @(posedge clk) begin
        if (!resetn) begin
            state <= S_IDLE;
            valid_bits <= '0;
            fill_cnt <= '0;
            resp_q <= 32'b0;
        end
        else begin
            unique case (state)
                S_IDLE:
                    if (c_valid)
                        state <= S_LOOKUP;

                S_LOOKUP:
                    if (c_write) begin
                        state <= S_WRITE;
                    end
                    else if (hit) begin
                        state <= S_IDLE;
                    end
                    else begin
                        fill_cnt <= '0;
                        valid_bits[c_idx] <= 1'b0;
                        state <= S_FILL;
                    end

                S_FILL:
                    if (m_ready) begin
                        if (fill_cnt == c_off)
                            resp_q <= m_rdata;
                        fill_cnt <= fill_cnt + 1'b1;
                        if (fill_last) begin
                            valid_bits[c_idx] <= 1'b1;
                            state <= S_RESP;
                        end
                    end

                S_RESP:
                    state <= S_IDLE;

                S_WRITE:
                    if (m_ready)
                        state <= S_IDLE;

                default:
                    state <= S_IDLE;
            endcase

            if (invalidate)
                valid_bits <= '0;
        end
    end

endmodule
