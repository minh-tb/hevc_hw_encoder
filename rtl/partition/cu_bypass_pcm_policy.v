`timescale 1ns / 1ps
//=============================================================================
// cu_bypass_pcm_policy.v
// Leaf CU Transquant-Bypass / I_PCM RD Policy Engine
//
// Estimates coding cost from planar first differences using the active Q8
// lambda. When I_PCM is chosen, replays raw CTU samples directly to
// reconstruction and CABAC without entering prediction, transform, or
// coefficient coding.
//=============================================================================

module cu_bypass_pcm_policy #(parameter PIXEL_WIDTH = 10) (
    input  wire [1:0]  depth_code,
    input wire [1:0] chroma_format,
    input  wire        clk,
    input  wire        rst_n,
    input  wire        load,
    input  wire        wr_bank,
    input  wire        rd_bank,
    input  wire [11:0] wr_addr,
    input  wire [PIXEL_WIDTH-1:0]  y_in,
    input  wire [PIXEL_WIDTH-1:0]  u_in,
    input  wire [PIXEL_WIDTH-1:0]  v_in,
    input  wire        request,
    input  wire        accept,
    input  wire        exact,
    input  wire        allow_bypass,
    input  wire        allow_pcm,
    input  wire [5:0]  x0,
    input  wire [5:0]  y0,
    input  wire [5:0]  qp,
    input  wire [6:0]  size,
    input  wire [27:0] lambda,
    output wire        decided,
    output reg         use_pcm,
    output reg         use_bypass,
    output wire        valid,
    output wire        last,
    output wire [PIXEL_WIDTH-1:0]  pel,
    output reg  [5:0]  x,
    output reg  [5:0]  y,
    output reg  [1:0]  comp
);

    wire mono = chroma_format == 0;
    wire full_width = chroma_format == 3;
    wire full_height = chroma_format != 1;
    localparam C_BITS = PIXEL_WIDTH > 10 ? 12 : 10;
    localparam C_RAM_STYLE = PIXEL_WIDTH > 10 ? "ultra" : "block";
    wire [11:0] pcm_samples;
    pcm_sample_count u_samples(.chroma_format(chroma_format),
        .log2_size(size == 32 ? 3'd5 : size == 16 ? 3'd4 : 3'd3), .samples(pcm_samples));
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] lum [0:8191];
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] cb [0:(2<<C_BITS)-1];
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] cr [0:(2<<C_BITS)-1];

    localparam [3:0]
        IDLE     = 4'd0,
        SCAN     = 4'd1,
        TAIL     = 4'd2,
        COST     = 4'd3,
        SELECT   = 4'd4,
        HOLD     = 4'd5,
        RAW      = 4'd6,
        END_RAW  = 4'd7,
        ADD_COST = 4'd8;

    reg [3:0] state;
    reg [5:0] sx, sy, xx, yy, side;
    reg       bank;
    reg [1:0] plane;
    reg [PIXEL_WIDTH-1:0] ly, lu, lv, prev;
    reg       vld, first, eoc;

    wire       scanning = (state == SCAN) || (state == RAW);
    wire sx_full = plane == 0 || full_width;
    wire sy_full = plane == 0 || full_height;
    wire [5:0] last_x = (sx_full ? side : side >> 1) - 1'b1;
    wire [5:0] last_y = (sy_full ? side : side >> 1) - 1'b1;
    wire [5:0] ax = (sx_full ? sx : sx >> 1) + xx;
    wire [5:0] ay = (sy_full ? sy : sy >> 1) + yy;
    wire tail = (xx == last_x) && (yy == last_y) && (mono || plane == 2'd2);
    // Chroma rows have 32 entries for 4:2:0 and 4:2:2, 64 for 4:4:4.
    wire [11:0] c_write = full_width ? wr_addr :
                          full_height ? {1'b0, wr_addr[11:6], wr_addr[5:1]} :
                                        {2'b0, wr_addr[11:7], wr_addr[5:1]};
    wire [11:0] c_read = full_width ? {ay, ax} : {1'b0, ay, ax[4:0]};

    always @(posedge clk) begin
        if (load) begin
            lum[{wr_bank, wr_addr}] <= y_in;
            if (!mono) begin
                cb[{wr_bank, c_write[C_BITS-1:0]}] <= u_in;
                cr[{wr_bank, c_write[C_BITS-1:0]}] <= v_in;
            end
        end
        ly    <= lum[{bank, ay, ax}];
        lu    <= cb[{bank, c_read[C_BITS-1:0]}];
        lv    <= cr[{bank, c_read[C_BITS-1:0]}];
        comp  <= plane;
        x     <= ax;
        y     <= ay;
        vld   <= scanning;
        first <= (xx == 6'd0);
        eoc   <= tail;
    end

    assign pel     = (comp == 2'd0) ? ly : (comp == 2'd1) ? lu : lv;
    assign valid   = vld && ((state == RAW) || (state == END_RAW));
    assign last    = valid && eoc;
    assign decided = (state == HOLD);

    wire [3:0] sample_depth = PIXEL_WIDTH == 10 ? 4'd10 :
                              depth_code == 0 ? 4'd8 : depth_code == 2 ? 4'd12 : 4'd10;
    wire [PIXEL_WIDTH-1:0] midpoint = 1'b1 << (sample_depth-1'b1);
    wire [PIXEL_WIDTH-1:0] predictor = first ? midpoint : prev;
    wire [PIXEL_WIDTH-1:0] mag       = (pel > predictor) ? (pel - predictor) : (predictor - pel);

    function automatic [4:0] rate;
        input [PIXEL_WIDTH-1:0] z;
        // Signed residual estimate including significance and sign.
        begin
            if      (z == 0)   rate = 5'd1;
            else if (z < 2)    rate = 5'd3;
            else if (z < 4)    rate = 5'd4;
            else if (z < 8)    rate = 5'd5;
            else if (z < 16)   rate = 5'd6;
            else if (z < 32)   rate = 5'd7;
            else if (z < 64)   rate = 5'd9;
            else if (z < 128)  rate = 5'd11;
            else if (z < 256)  rate = 5'd13;
            else if (z < 512)  rate = 5'd15;
            else if (z < 1024) rate = 5'd17;
            else if (z < 2048) rate = 5'd19;
            else               rate = 5'd21;
        end
    endfunction

    reg  [3:0]        shift;
    reg  [27:0]       lam;
    reg  [15:0]       raw_bits, normal_bits, exact_bits;
    reg  [35:0]       distortion;
    reg  [47:0]       normal_cost, exact_cost, pcm_cost;

    // Keep BRAM read, magnitude, quantization and the DSP multiply on
    // separate cycles. Only the cost scan enters this pipeline.
    reg  [2:0]        cost_valid, cost_last;
    reg  [PIXEL_WIDTH-1:0]        magnitude, delayed_mag;
    reg  [PIXEL_WIDTH:0]       rounded;
    reg signed [PIXEL_WIDTH:0] error;
    reg  [2*PIXEL_WIDTH+1:0]       square;
    reg  [4:0]        normal_rate, exact_rate;
    reg  [47:0]       normal_product;

    wire [PIXEL_WIDTH:0] step      = 11'd1 << shift;
    wire [PIXEL_WIDTH:0] half_step = step >> 1;
    wire [PIXEL_WIDTH:0] biased    = {1'b0, magnitude} + half_step;

    always @(posedge clk) begin
        if (!rst_n) begin
            cost_valid <= 3'd0;
            cost_last  <= 3'd0;
        end else begin
            cost_valid <= {cost_valid[1:0], vld && ((state == SCAN) || (state == TAIL))};
            cost_last  <= {cost_last[1:0], eoc};
        end
        magnitude   <= mag;
        delayed_mag <= magnitude;
        rounded     <= biased >> shift;
        // Centered remainder equals the negative of reconstruction error.
        error       <= $signed(biased & (step - 1'b1)) - $signed(half_step);
        normal_rate <= rate(rounded[PIXEL_WIDTH-1:0]);
        exact_rate  <= rate(delayed_mag);
        square      <= error * error;
    end

    wire choose_exact = exact || (allow_bypass && (exact_cost < normal_cost));

    always @(posedge clk) begin
        if (!rst_n) begin
            state      <= IDLE;
            use_pcm    <= 1'b0;
            use_bypass <= 1'b0;
            xx         <= 6'd0;
            yy         <= 6'd0;
            plane      <= 2'd0;
        end else begin
            if (scanning) begin
                if (xx != last_x) begin
                    xx <= xx + 6'd1;
                end else begin
                    xx <= 6'd0;
                    if (yy != last_y) begin
                        yy <= yy + 6'd1;
                    end else begin
                        yy    <= 6'd0;
                        plane <= (mono || plane == 2'd2) ? 2'd0 : (plane + 2'd1);
                    end
                end
            end

            if (vld && ((state == SCAN) || (state == TAIL)))
                prev <= pel;

            if (cost_valid[2]) begin
                normal_bits <= normal_bits + normal_rate;
                exact_bits  <= exact_bits + exact_rate;
                distortion  <= distortion + square;
            end

            case (state)
                IDLE: begin
                    if (request) begin
                        sx   <= x0;
                        sy   <= y0;
                        side <= size[5:0];
                        bank <= rd_bank;
                        shift <= qp / 6 + 1;
                        lam  <= lambda;
                        // Include flag, termination and alignment budget.
                        raw_bits    <= pcm_samples * sample_depth + 16'd16;
                        normal_bits <= 16'd12;
                        exact_bits  <= 16'd13;
                        distortion  <= 36'd0;
                        state       <= SCAN;
                    end
                end
                SCAN: begin
                    if (tail) state <= TAIL;
                end
                TAIL: begin
                    if (cost_valid[2] && cost_last[2]) state <= COST;
                end
                COST: begin
                    normal_product <= normal_bits * lam;
                    exact_cost     <= exact_bits * lam;
                    pcm_cost       <= raw_bits * lam;
                    state          <= ADD_COST;
                end
                ADD_COST: begin
                    normal_cost <= ({12'd0, distortion} << 8) + normal_product;
                    state       <= SELECT;
                end
                SELECT: begin
                    use_pcm    <= allow_pcm && (pcm_cost < (choose_exact ? exact_cost : normal_cost));
                    use_bypass <= choose_exact;
                    state      <= HOLD;
                end
                HOLD: begin
                    if (accept) state <= use_pcm ? RAW : IDLE;
                end
                RAW: begin
                    if (tail) state <= END_RAW;
                end
                END_RAW: state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end

endmodule
