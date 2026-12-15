//=============================================================================
// hpel_filter_luma.v
// 8-tap Quarter-Pel Luma Interpolation Filter — generates H, V, HV positions
//
// Mapped from HM source:
//   TLibCommon/TComInterpolationFilter.cpp :: TComInterpolationFilter::filter<N>()
//   TLibCommon/TComInterpolationFilter.h   :: IF_INTERNAL_PREC, IF_FILTER_PREC
//   TLibCommon/TComRom.cpp                 :: g_lumaFilter[frac][tap]
//
// HM half-pel luma filter coefficients (frac=2, g_lumaFilter[2]):
//   { -1, 4, -11, 40, 40, -11, 4, -1 }  — sums to 64 (= 2^IF_FILTER_PREC)
//   Symmetric: coeff[k] == coeff[7-k]
//
// HM filter formula (one output sample, isFirst=isLast=true for H-only pass):
//   sum = Σ g_lumaFilter[2][k] × src[pos + k - 3]  for k = 0..7
//   out = ClipBD( (sum + 32) >> 6,  bitDepth )      // >>IF_FILTER_PREC, +round
//
// For HV, retain the unbiased horizontal result at internal precision.
// The vertical stage rounds once when converting to an output sample.
//
// Symmetry exploitation (halves multiplier count):
//   p[0..3] = pair sums: p[j] = src[j] + src[7-j]
//   sum = 40×p[3]  - 11×p[2]  + 4×p[1]  - p[0]
//   Implemented as shift-and-add (no multipliers needed):
//     40 = 32+8 = (<<5)+(<<3)
//     11 = 8+2+1 = (<<3)+(<<1)+1
//      4 = (<<2)
//      1 = identity
//
// Architecture — 3-stage pipeline:
//
//   Stage 1: Compute h_int[BLK_EXT][BLK_SIZE] and v_sum[BLK_SIZE][BLK_SIZE]
//            in parallel from ref_ext_flat (all combinational → registered)
//            BLK_EXT = BLK_SIZE+7 rows of H intermediates needed for HV V-pass
//
//   Stage 2: Normalize h_int[row+3] → h_out (H done)
//            Apply V filter on s1_hint → hv_sum[BLK_SIZE][BLK_SIZE]
//            Pass s1_vsum through (registered)
//
//   Stage 3: Normalize v_out from s2_vsum (>>6, clip)
//            Normalize hv_out from s2_hvsum (>>(6 + headroom), clip)
//            Pass h_out through → outputs valid
//
//   Total latency: 3 clock cycles
//
// An intermediate sample retains 14 - BitDepth fractional bits in a signed
// 16-bit lane. Shift the first FIR result by BitDepth - 8 without rounding.
// The second FIR uses six coefficient bits in addition to that headroom.
//
// Reference block layout (ref_ext_flat, row-major):
//   ref_ext_flat[PW*(BLK_EXT*r + c) +: PW] = ref_ext[r][c]
//   Origin offset: (3, 3) = first integer-pel sample aligned to block corner
//   Rows  0..2  = 3 pixels above block (filter border)
//   Rows  3..6  = block rows (for BLK_SIZE=4)
//   Rows  7..10 = 4 pixels below block
//   Cols  0..2  = 3 pixels left
//   Cols  3..6  = block cols
//   Cols  7..10 = 4 pixels right
//=============================================================================

`include "parameter_pkg.vh"

module hpel_filter_luma #(
    parameter PIXEL_WIDTH = `PIXEL_WIDTH,         // 10
    parameter BLK_SIZE    = 4,                    // output block (NxN)
    parameter FOLD_MODE   = 0,                    // 0=3-stage parallel (MC), 1=4-lane folded FIR (FME)

    // Derived — do not override
    parameter BLK_EXT     = BLK_SIZE + 7,         // 11: extended reference rows/cols
    parameter H_INT_W     = PIXEL_WIDTH + 8,      // 18: H intermediate (16× pixel scale after >>> shift1)
    parameter HV_SUM_W    = PIXEL_WIDTH + 15,     // 25: HV sum (1024× scale)
    parameter INTERM_WIDTH = 16      // 16: unclipped intermediate representation (matching HM Short)
)(
    input  wire clk,
    input  wire [1:0] depth_code,
    input  wire rst_n,
    input  wire valid_in,
    input  wire [1:0] frac_x,
    input  wire [1:0] frac_y,

    // Extended reference block: BLK_EXT × BLK_EXT = 11×11 pixels (for BLK_SIZE=4)
    // ref_ext[r][c] = ref_ext_flat[ PW*(BLK_EXT*r + c) +: PW ]
    input  wire [PIXEL_WIDTH*BLK_EXT*BLK_EXT - 1 : 0] ref_ext_flat,

    // Three half-pel output blocks (all computed in parallel, same latency)
    // out[r][c] = out_flat[ PW*(BLK_SIZE*r + c) +: PW ]
    output reg  valid_out,
    output reg  [PIXEL_WIDTH*BLK_SIZE*BLK_SIZE - 1 : 0] h_out_flat,   // H half-pel (uni-pred)
    output reg  [PIXEL_WIDTH*BLK_SIZE*BLK_SIZE - 1 : 0] v_out_flat,   // V half-pel (uni-pred)
    output reg  [PIXEL_WIDTH*BLK_SIZE*BLK_SIZE - 1 : 0] hv_out_flat,  // HV diagonal (uni-pred)
    output reg  [INTERM_WIDTH*BLK_SIZE*BLK_SIZE - 1 : 0] h_interm_flat,  // H 14-bit intermediate
    output reg  [INTERM_WIDTH*BLK_SIZE*BLK_SIZE - 1 : 0] v_interm_flat,  // V 14-bit intermediate
    output reg  [INTERM_WIDTH*BLK_SIZE*BLK_SIZE - 1 : 0] hv_interm_flat  // HV 14-bit intermediate
);
    wire [3:0] sample_depth = PIXEL_WIDTH == 10 ? 4'd10 :
                              depth_code == 0 ? 4'd8 : depth_code == 2 ? 4'd12 : 4'd10;
    wire [2:0] shift1 = sample_depth - 8;
    wire [2:0] headroom = 14 - sample_depth;
    wire [PIXEL_WIDTH-1:0] max_pel = (1 << sample_depth) - 1'b1;
    wire signed [31:0] round_h = 32'sd1 <<< (headroom - 1'b1);
    wire signed [31:0] round_hv = round_h <<< 6;


    // =========================================================================
    // Helper functions
    // =========================================================================

    function automatic signed [H_INT_W-1:0] fir8;
        input [1:0] frac;
        input [PIXEL_WIDTH-1:0] p0, p1, p2, p3, p4, p5, p6, p7;
        reg signed [H_INT_W-1:0] t0, t1, t2, t3, t4, t5, t6;
        reg signed [H_INT_W-1:0] s0, s1, s2, s3;
        begin
            if (frac[0]) begin
                // Quarter-pel: frac==1 uses (p0..p6), frac==3 uses reversed (p7..p1)
                t0 = $signed({1'b0, frac[1] ? p7 : p0});
                t1 = $signed({1'b0, frac[1] ? p6 : p1});
                t2 = $signed({1'b0, frac[1] ? p5 : p2});
                t3 = $signed({1'b0, frac[1] ? p4 : p3});
                t4 = $signed({1'b0, frac[1] ? p3 : p4});
                t5 = $signed({1'b0, frac[1] ? p2 : p5});
                t6 = $signed({1'b0, frac[1] ? p1 : p6});
                // Coeffs: {-1, +4, -10, +58, +17, -5, +1}
                // 58 = 64 - 4 - 2; 17 = 16 + 1; 10 = 8 + 2; 5 = 4 + 1
                fir8 = ((t3 <<< 6) - (t3 <<< 2) - (t3 <<< 1))
                     + ((t4 <<< 4) + t4)
                     - ((t2 <<< 3) + (t2 <<< 1))
                     - ((t5 <<< 2) + t5)
                     + (t1 <<< 2)
                     + (t6 - t0);
            end else if (frac == 2'd2) begin
                // Half-pel symmetric: {-1, 4, -11, 40, 40, -11, 4, -1}
                s0 = $signed({1'b0, p0}) + $signed({1'b0, p7});
                s1 = $signed({1'b0, p1}) + $signed({1'b0, p6});
                s2 = $signed({1'b0, p2}) + $signed({1'b0, p5});
                s3 = $signed({1'b0, p3}) + $signed({1'b0, p4});
                fir8 = ((s3 <<< 5) + (s3 <<< 3))
                     - ((s2 <<< 3) + (s2 <<< 1) + s2)
                     + (s1 <<< 2)
                     - s0;
            end else begin
                fir8 = $signed({1'b0, p3}) <<< 6;
            end
        end
    endfunction

    function automatic signed [HV_SUM_W-1:0] fir8_hint;
        input [1:0] frac;
        input signed [H_INT_W-1:0] p0, p1, p2, p3, p4, p5, p6, p7;
        reg signed [HV_SUM_W-1:0] t0, t1, t2, t3, t4, t5, t6;
        reg signed [HV_SUM_W-1:0] s0, s1, s2, s3;
        begin
            if (frac[0]) begin
                t0 = frac[1] ? p7 : p0;
                t1 = frac[1] ? p6 : p1;
                t2 = frac[1] ? p5 : p2;
                t3 = frac[1] ? p4 : p3;
                t4 = frac[1] ? p3 : p4;
                t5 = frac[1] ? p2 : p5;
                t6 = frac[1] ? p1 : p6;
                fir8_hint = ((t3 <<< 6) - (t3 <<< 2) - (t3 <<< 1))
                          + ((t4 <<< 4) + t4)
                          - ((t2 <<< 3) + (t2 <<< 1))
                          - ((t5 <<< 2) + t5)
                          + (t1 <<< 2)
                          + (t6 - t0);
            end else if (frac == 2'd2) begin
                s0 = p0 + p7;
                s1 = p1 + p6;
                s2 = p2 + p5;
                s3 = p3 + p4;
                fir8_hint = ((s3 <<< 5) + (s3 <<< 3))
                          - ((s2 <<< 3) + (s2 <<< 1) + s2)
                          + (s1 <<< 2)
                          - s0;
            end else begin
                fir8_hint = $signed(p3) <<< 6;
            end
        end
    endfunction

    // Clip signed value to [0, 2^PIXEL_WIDTH - 1]
    function automatic [PIXEL_WIDTH-1:0] clip_px;
        input signed [HV_SUM_W-1:0] v;
        begin
            if (v[HV_SUM_W-1]) // MSB check natively protects against negative numbers
                clip_px = {PIXEL_WIDTH{1'b0}};
            else if (v > $signed({{(HV_SUM_W-PIXEL_WIDTH){1'b0}}, max_pel}))
                clip_px = max_pel;
            else
                clip_px = v[PIXEL_WIDTH-1:0];
        end
    endfunction

    // =========================================================================
    // Reference pixel extraction helper (combinational)
    // =========================================================================
    function automatic [PIXEL_WIDTH-1:0] ref_px;
        input [PIXEL_WIDTH*BLK_EXT*BLK_EXT-1:0] flat;
        input integer r, c;
        begin
            ref_px = flat[PIXEL_WIDTH*(BLK_EXT*r + c) +: PIXEL_WIDTH];
        end
    endfunction

    // =========================================================================
    // STAGE 1 / 2 / 3 — FOLD_MODE == 0 (Parallel) vs FOLD_MODE == 1 (4-FIR Folded)
    // =========================================================================
    generate
    if (FOLD_MODE == 0) begin : gen_parallel

        // Stage 1 output registers
        reg signed [H_INT_W-1:0]  s1_hint [0:BLK_EXT-1][0:BLK_SIZE-1]; // H intermediate
        reg signed [H_INT_W-1:0]  s1_vsum [0:BLK_SIZE-1][0:BLK_SIZE-1]; // V sum (integers)
        reg                        s1_valid;
        reg [1:0]                  s1_frac_y;


        // Stage 1 register update
        always @(posedge clk or negedge rst_n) begin : horizontal
            integer i, j;
            if (!rst_n) begin
                s1_valid <= 1'b0;
                s1_frac_y <= 2'd0;
            end else begin
                s1_valid <= valid_in;
                if (valid_in) begin
                    s1_frac_y <= frac_y;

                    // ---- H intermediate: BLK_EXT rows × BLK_SIZE cols ----
                    for (i = 0; i < BLK_EXT; i = i + 1) begin   // row 0..10
                        for (j = 0; j < BLK_SIZE; j = j + 1) begin  // out col 0..3
                            // 8 taps: ref_ext[i][j+0..j+7], pairs for symmetry
                            begin : h_compute
                                s1_hint[i][j] <= fir8(frac_x,
                                    ref_px(ref_ext_flat, i, j+0),
                                    ref_px(ref_ext_flat, i, j+1),
                                    ref_px(ref_ext_flat, i, j+2),
                                    ref_px(ref_ext_flat, i, j+3),
                                    ref_px(ref_ext_flat, i, j+4),
                                    ref_px(ref_ext_flat, i, j+5),
                                    ref_px(ref_ext_flat, i, j+6),
                                    ref_px(ref_ext_flat, i, j+7)
                                ) >>> shift1; // Plain truncation per ITU-T H.265 Clause 8.5.3.3.3 (NO +2 offset)
                            end
                        end
                    end

                    // ---- V sum on integer pixels: BLK_SIZE × BLK_SIZE ----
                    for (i = 0; i < BLK_SIZE; i = i + 1) begin   // block row 0..3
                        for (j = 0; j < BLK_SIZE; j = j + 1) begin  // block col 0..3
                            // V tap at col j+3, rows i..i+7  (integer pixels)
                            begin : v_compute
                                s1_vsum[i][j] <= fir8(frac_y,
                                    ref_px(ref_ext_flat, i+0, j+3),
                                    ref_px(ref_ext_flat, i+1, j+3),
                                    ref_px(ref_ext_flat, i+2, j+3),
                                    ref_px(ref_ext_flat, i+3, j+3),
                                    ref_px(ref_ext_flat, i+4, j+3),
                                    ref_px(ref_ext_flat, i+5, j+3),
                                    ref_px(ref_ext_flat, i+6, j+3),
                                    ref_px(ref_ext_flat, i+7, j+3)
                                );
                            end
                        end
                    end
                end
            end
        end

        // STAGE 2
        reg [PIXEL_WIDTH-1:0]      s2_hout      [0:BLK_SIZE-1][0:BLK_SIZE-1];
        reg signed [HV_SUM_W-1:0]  s2_hvsum     [0:BLK_SIZE-1][0:BLK_SIZE-1];
        reg signed [H_INT_W-1:0]   s2_vsum      [0:BLK_SIZE-1][0:BLK_SIZE-1];
        reg signed [H_INT_W-1:0]   s2_hint_hold [0:BLK_SIZE-1][0:BLK_SIZE-1];
        reg                        s2_valid;

        always @(posedge clk or negedge rst_n) begin : vertical
            integer i, j;
            if (!rst_n) begin
                s2_valid <= 1'b0;
            end else begin
                s2_valid <= s1_valid;

                if (s1_valid) begin
                    for (i = 0; i < BLK_SIZE; i = i + 1) begin
                        for (j = 0; j < BLK_SIZE; j = j + 1) begin

                            begin : h_norm
                                reg signed [HV_SUM_W-1:0] shifted_h;
                                shifted_h = (s1_hint[i+3][j] + round_h) >>> headroom;
                                s2_hout[i][j] <= clip_px(shifted_h);
                                s2_hint_hold[i][j] <= s1_hint[i+3][j];
                            end

                            begin : hv_sum_calc
                                s2_hvsum[i][j] <= fir8_hint(s1_frac_y,
                                    s1_hint[i+0][j],
                                    s1_hint[i+1][j],
                                    s1_hint[i+2][j],
                                    s1_hint[i+3][j],
                                    s1_hint[i+4][j],
                                    s1_hint[i+5][j],
                                    s1_hint[i+6][j],
                                    s1_hint[i+7][j]
                                );
                            end

                            s2_vsum[i][j] <= s1_vsum[i][j];
                        end
                    end
                end
            end
        end

        // STAGE 3
        always @(posedge clk or negedge rst_n) begin : normalization
            integer i, j;
            if (!rst_n) begin
                valid_out      <= 1'b0;
                h_out_flat     <= {(PIXEL_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                v_out_flat     <= {(PIXEL_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                hv_out_flat    <= {(PIXEL_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                h_interm_flat  <= {(INTERM_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                v_interm_flat  <= {(INTERM_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                hv_interm_flat <= {(INTERM_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
            end else begin
                valid_out <= s2_valid;

                if (s2_valid) begin
                    for (i = 0; i < BLK_SIZE; i = i + 1) begin
                        for (j = 0; j < BLK_SIZE; j = j + 1) begin

                            h_out_flat[PIXEL_WIDTH*(BLK_SIZE*i+j) +: PIXEL_WIDTH]
                                <= s2_hout[i][j];
                            h_interm_flat[INTERM_WIDTH*(BLK_SIZE*i+j) +: INTERM_WIDTH]
                                <= s2_hint_hold[i][j][INTERM_WIDTH-1:0];

                            begin : v_norm
                                reg signed [HV_SUM_W-1:0] shifted_v;
                                shifted_v = (s2_vsum[i][j] + 32'sd32) >>> 6;
                                v_out_flat[PIXEL_WIDTH*(BLK_SIZE*i+j) +: PIXEL_WIDTH]
                                    <= clip_px(shifted_v);
                            end
                            v_interm_flat[INTERM_WIDTH*(BLK_SIZE*i+j) +: INTERM_WIDTH]
                                <= (s2_vsum[i][j] >>> shift1);

                            begin : hv_norm
                                reg signed [HV_SUM_W-1:0] shifted_hv;
                                shifted_hv = (s2_hvsum[i][j] + round_hv) >>> (headroom + 6);
                                hv_out_flat[PIXEL_WIDTH*(BLK_SIZE*i+j) +: PIXEL_WIDTH]
                                    <= clip_px(shifted_hv);
                            end
                            hv_interm_flat[INTERM_WIDTH*(BLK_SIZE*i+j) +: INTERM_WIDTH]
                                <= (s2_hvsum[i][j] >>> 6);
                        end
                    end
                end
            end
        end

    end else begin : gen_folded_4fir
        // 4 unified fir8_hint lanes (1 row of 4 pixels/cycle) + registered output stage
        localparam [2:0]
            F_IDLE     = 3'd0,
            F_H_ONLY   = 3'd1,
            F_V_ONLY   = 3'd2,
            F_HV_H     = 3'd3,
            F_HV_WAIT  = 3'd4,
            F_HV_V     = 3'd5,
            F_DRAIN    = 3'd6;

        localparam [1:0]
            RES_H    = 2'd0,
            RES_V    = 2'd1,
            RES_HV_H = 2'd2,
            RES_HV_V = 2'd3;

        reg [2:0] f_state;
        reg [1:0] f_frac_x, f_frac_y;
        reg [3:0] f_row;
        reg [PIXEL_WIDTH*BLK_EXT*BLK_EXT-1:0] f_ref_ext;
        reg signed [H_INT_W-1:0] s1_hint [0:BLK_EXT-1][0:BLK_SIZE-1];

        // Stage A->B tap registers (isolate 11:1 row/state mux from FIR adder tree)
        reg                      tap_v;
        reg [1:0]                tap_frac;
        reg [1:0]                tap_mode;
        reg [3:0]                tap_row;
        reg                      tap_last;
        reg signed [H_INT_W-1:0] tap_r [0:BLK_SIZE-1][0:7];

        // Registered FIR output stage (guarantees > 200 MHz timing)
        reg        fir_res_v;
        reg [1:0]  fir_res_mode;
        reg [3:0]  fir_res_row;
        reg        fir_res_last;
        reg signed [HV_SUM_W-1:0] fir_res [0:BLK_SIZE-1];

        // 4 unified FIR operand rows selected combinationally from f_state & f_row
        reg [1:0]                 lane_frac;
        reg signed [H_INT_W-1:0]  lane_tap [0:BLK_SIZE-1][0:7];
        reg [3:0]                 h_src_row;
        integer li, lj;

        always @(*) begin
            lane_frac = (f_state == F_H_ONLY || f_state == F_HV_H) ? f_frac_x : f_frac_y;
            h_src_row = (f_state == F_H_ONLY) ? (f_row + 4'd3) : f_row;
            for (lj = 0; lj < BLK_SIZE; lj = lj + 1) begin
                for (li = 0; li < 8; li = li + 1) begin
                    if (f_state == F_H_ONLY || f_state == F_HV_H) begin
                        lane_tap[lj][li] = $signed({{(H_INT_W-PIXEL_WIDTH){1'b0}}, ref_px(f_ref_ext, h_src_row, lj + li)});
                    end else if (f_state == F_V_ONLY) begin
                        lane_tap[lj][li] = $signed({{(H_INT_W-PIXEL_WIDTH){1'b0}}, ref_px(f_ref_ext, f_row + li, lj + 3)});
                    end else begin
                        lane_tap[lj][li] = s1_hint[f_row + li][lj];
                    end
                end
            end
        end

        wire signed [HV_SUM_W-1:0] lane_out [0:BLK_SIZE-1];
        genvar gl;
        for (gl = 0; gl < BLK_SIZE; gl = gl + 1) begin : gen_4fir_lanes
            assign lane_out[gl] = fir8_hint(tap_frac,
                tap_r[gl][0], tap_r[gl][1], tap_r[gl][2], tap_r[gl][3],
                tap_r[gl][4], tap_r[gl][5], tap_r[gl][6], tap_r[gl][7]);
        end

        integer fi, fj;
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                f_state        <= F_IDLE;
                f_frac_x       <= 2'd0;
                f_frac_y       <= 2'd0;
                f_row          <= 4'd0;
                f_ref_ext      <= {(PIXEL_WIDTH*BLK_EXT*BLK_EXT){1'b0}};
                tap_v          <= 1'b0;
                tap_frac       <= 2'd0;
                tap_mode       <= 2'd0;
                tap_row        <= 4'd0;
                tap_last       <= 1'b0;
                for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin
                    for (fi = 0; fi < 8; fi = fi + 1) tap_r[fj][fi] <= {H_INT_W{1'b0}};
                end
                fir_res_v      <= 1'b0;
                fir_res_mode   <= 2'd0;
                fir_res_row    <= 4'd0;
                fir_res_last   <= 1'b0;
                for (fj = 0; fj < BLK_SIZE; fj = fj + 1) fir_res[fj] <= {HV_SUM_W{1'b0}};
                valid_out      <= 1'b0;
                h_out_flat     <= {(PIXEL_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                v_out_flat     <= {(PIXEL_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                hv_out_flat    <= {(PIXEL_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                h_interm_flat  <= {(INTERM_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                v_interm_flat  <= {(INTERM_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
                hv_interm_flat <= {(INTERM_WIDTH*BLK_SIZE*BLK_SIZE){1'b0}};
            end else begin
                valid_out <= 1'b0;
                tap_v     <= 1'b0;
                fir_res_v <= 1'b0;

                // Stage B: compute 4 FIR lanes from registered taps -> fir_res
                if (tap_v) begin
                    fir_res_v    <= 1'b1;
                    fir_res_mode <= tap_mode;
                    fir_res_row  <= tap_row;
                    fir_res_last <= tap_last;
                    for (fj = 0; fj < BLK_SIZE; fj = fj + 1) fir_res[fj] <= lane_out[fj];
                end

                // Normalize / store registered FIR output stage
                if (fir_res_v) begin
                    case (fir_res_mode)
                        RES_H: begin
                            for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin : fn_h
                                reg signed [HV_SUM_W-1:0] hint_s, sh_h;
                                hint_s = fir_res[fj] >>> shift1;
                                sh_h   = (hint_s + round_h) >>> headroom;
                                h_interm_flat[INTERM_WIDTH*(BLK_SIZE*fir_res_row + fj) +: INTERM_WIDTH] <= hint_s;
                                 h_out_flat[PIXEL_WIDTH*(BLK_SIZE*fir_res_row + fj) +: PIXEL_WIDTH] <= clip_px(sh_h);
                            end
                            if (fir_res_last) valid_out <= 1'b1;
                        end
                        RES_V: begin
                            for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin : fn_v
                                reg signed [HV_SUM_W-1:0] sh_v;
                                sh_v = (fir_res[fj] + 32'sd32) >>> 6;
                                v_interm_flat[INTERM_WIDTH*(BLK_SIZE*fir_res_row + fj) +: INTERM_WIDTH] <= fir_res[fj] >>> shift1;
                                 v_out_flat[PIXEL_WIDTH*(BLK_SIZE*fir_res_row + fj) +: PIXEL_WIDTH] <= clip_px(sh_v);
                            end
                            if (fir_res_last) valid_out <= 1'b1;
                        end
                        RES_HV_H: begin
                            for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin : fn_hvh
                                reg signed [HV_SUM_W-1:0] hint_hv;
                                hint_hv = fir_res[fj] >>> shift1;
                                s1_hint[fir_res_row][fj] <= hint_hv[H_INT_W-1:0];
                            end
                        end
                        RES_HV_V: begin
                            for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin : fn_hvv
                                reg signed [HV_SUM_W-1:0] sh_hv;
                                sh_hv = (fir_res[fj] + round_hv) >>> (headroom + 6);
                                hv_interm_flat[INTERM_WIDTH*(BLK_SIZE*fir_res_row + fj) +: INTERM_WIDTH] <= fir_res[fj] >>> 6;
                                 hv_out_flat[PIXEL_WIDTH*(BLK_SIZE*fir_res_row + fj) +: PIXEL_WIDTH] <= clip_px(sh_hv);
                            end
                            if (fir_res_last) valid_out <= 1'b1;
                        end
                    endcase
                end

                case (f_state)
                    F_IDLE: begin
                        if (valid_in) begin
                            f_frac_x  <= frac_x;
                            f_frac_y  <= frac_y;
                            f_ref_ext <= ref_ext_flat;
                            f_row     <= 4'd0;
                            if (frac_x == 2'd0 && frac_y == 2'd0) begin
                                for (fi = 0; fi < BLK_SIZE; fi = fi + 1) begin
                                    for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin
                                        h_interm_flat[INTERM_WIDTH*(BLK_SIZE*fi+fj) +: INTERM_WIDTH] <= ref_px(ref_ext_flat, fi+3, fj+3) << headroom;
                                        v_interm_flat[INTERM_WIDTH*(BLK_SIZE*fi+fj) +: INTERM_WIDTH] <= ref_px(ref_ext_flat, fi+3, fj+3) << headroom;
                                        hv_interm_flat[INTERM_WIDTH*(BLK_SIZE*fi+fj) +: INTERM_WIDTH] <= ref_px(ref_ext_flat, fi+3, fj+3) << headroom;
                                        h_out_flat [PIXEL_WIDTH*(BLK_SIZE*fi+fj) +: PIXEL_WIDTH] <= ref_px(ref_ext_flat, fi+3, fj+3);
                                        v_out_flat [PIXEL_WIDTH*(BLK_SIZE*fi+fj) +: PIXEL_WIDTH] <= ref_px(ref_ext_flat, fi+3, fj+3);
                                        hv_out_flat[PIXEL_WIDTH*(BLK_SIZE*fi+fj) +: PIXEL_WIDTH] <= ref_px(ref_ext_flat, fi+3, fj+3);
                                    end
                                end
                                valid_out <= 1'b1;
                            end else if (frac_y == 2'd0) begin
                                f_state <= F_H_ONLY;
                            end else if (frac_x == 2'd0) begin
                                f_state <= F_V_ONLY;
                            end else begin
                                f_state <= F_HV_H;
                            end
                        end
                    end

                    F_H_ONLY: begin
                        tap_v    <= 1'b1;
                        tap_frac <= lane_frac;
                        tap_mode <= RES_H;
                        tap_row  <= f_row;
                        tap_last <= (f_row == BLK_SIZE - 1);
                        for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin
                            for (fi = 0; fi < 8; fi = fi + 1) tap_r[fj][fi] <= lane_tap[fj][fi];
                        end
                        if (f_row == BLK_SIZE - 1) f_state <= F_DRAIN;
                        else                       f_row   <= f_row + 4'd1;
                    end

                    F_V_ONLY: begin
                        tap_v    <= 1'b1;
                        tap_frac <= lane_frac;
                        tap_mode <= RES_V;
                        tap_row  <= f_row;
                        tap_last <= (f_row == BLK_SIZE - 1);
                        for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin
                            for (fi = 0; fi < 8; fi = fi + 1) tap_r[fj][fi] <= lane_tap[fj][fi];
                        end
                        if (f_row == BLK_SIZE - 1) f_state <= F_DRAIN;
                        else                       f_row   <= f_row + 4'd1;
                    end

                    F_HV_H: begin
                        tap_v    <= 1'b1;
                        tap_frac <= lane_frac;
                        tap_mode <= RES_HV_H;
                        tap_row  <= f_row;
                        tap_last <= 1'b0;
                        for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin
                            for (fi = 0; fi < 8; fi = fi + 1) tap_r[fj][fi] <= lane_tap[fj][fi];
                        end
                        if (f_row == BLK_EXT - 1) begin
                            f_row   <= 4'd0;
                            f_state <= F_HV_WAIT;
                        end else begin
                            f_row <= f_row + 4'd1;
                        end
                    end

                    F_HV_WAIT: begin
                        if (f_row == 4'd0) begin
                            f_row <= 4'd1;
                        end else begin
                            f_row   <= 4'd0;
                            f_state <= F_HV_V;
                        end
                    end

                    F_HV_V: begin
                        tap_v    <= 1'b1;
                        tap_frac <= lane_frac;
                        tap_mode <= RES_HV_V;
                        tap_row  <= f_row;
                        tap_last <= (f_row == BLK_SIZE - 1);
                        for (fj = 0; fj < BLK_SIZE; fj = fj + 1) begin
                            for (fi = 0; fi < 8; fi = fi + 1) tap_r[fj][fi] <= lane_tap[fj][fi];
                        end
                        if (f_row == BLK_SIZE - 1) f_state <= F_DRAIN;
                        else                       f_row   <= f_row + 4'd1;
                    end

                    F_DRAIN: begin
                        if (valid_out) f_state <= F_IDLE;
                    end

                    default: f_state <= F_IDLE;
                endcase
            end
        end

    end
    endgenerate

    // =========================================================================
    // Simulation checks
    // =========================================================================
    // synthesis translate_off
    always @(posedge clk) begin
        if (valid_in) begin : px_check
            integer ri, ci;
            for (ri = 0; ri < BLK_EXT; ri = ri + 1)
                for (ci = 0; ci < BLK_EXT; ci = ci + 1)
                    if (ref_px(ref_ext_flat, ri, ci) > max_pel)
                        $display("WARN [hpel_luma] ref_ext[%0d][%0d]=%0d out of range",
                                 ri, ci, ref_px(ref_ext_flat, ri, ci));
        end
    end
    // synthesis translate_on

endmodule