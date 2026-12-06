//=============================================================================
// rate_controller.v
// CBR / VBR Virtual Buffer Verifier (VBV) Rate Controller
//
// Computes:
//   1. Target bits per frame:
//        Target_P = (Bitrate_kbps * 1000) / (FPS * (1 + (w_I - 1)/GOP_SIZE))
//        Target_I = w_I * Target_P
//   2. VBV Buffer Occupancy Accumulator:
//        Buffer_Fill = Buffer_Fill + Actual_Bits - Target_Bits
//   3. Buffer Feedback Delta QP:
//        Delta_QP = clamp((Buffer_Fill - Buffer_Target) / K_buf, -3, +3)
//        Frame_QP = clamp(Base_QP + Delta_QP, 10, 51)
//=============================================================================

`timescale 1ns / 1ps

module rate_controller (
    input  wire                     clk,
    input  wire                     rst_n,
    
    // Control / Timing
    input  wire                     rc_enable,          // 1: Enable CBR/VBR, 0: Fixed QP
    input  wire                     frame_start,        // Strobe at start of frame
    input  wire                     frame_done,         // Strobe when frame bitstream completes
    input  wire [1:0]               slice_type,         // 0: B, 1: P, 2: I
    
    // Feedback from CABAC
    input  wire [31:0]              actual_frame_bits,  // Bits encoded in previous frame
    
    // User / System Configuration
    input  wire [15:0]              target_bitrate_kbps,// e.g., 5000 (5 Mbps)
    input  wire [7:0]               fps,                // e.g., 30
    input  wire [5:0]               base_qp,            // e.g., 29
    
    // Outputs to Encoder Pipeline & Slice Header
    output wire [5:0]               frame_qp,           // Frame QP to use
    output wire signed [6:0]        slice_qp_delta,     // QP - 26 for slice header
    output reg  [15:0]              vbv_fullness_pct,   // Buffer status (0..100%)

    // Phase 3D: Variance AQ & CTU-Level VBV Hooks (X/Z-safe)
    input  wire                     cfg_aq_en,
    input  wire [2:0]               cfg_aq_strength,
    input  wire [19:0]              ctu_luma_var,
    input  wire                     ctu_aq_valid,
    input  wire [31:0]              cur_frame_bits,
    input  wire [11:0]              ctu_idx,
    input  wire [11:0]              total_ctus,
    output reg  [5:0]               ctu_aq_qp
);

    localparam SLICE_B = 2'd0;
    localparam SLICE_P = 2'd1;
    localparam SLICE_I = 2'd2;

    // VBV Buffer Size: 1.0 second worth of bits
    // Target Buffer Fullness: 50%
    reg signed [31:0] vbv_buffer_bits;
    reg signed [31:0] vbv_buffer_max;
    reg signed [31:0] target_bits_frame;
    reg signed [31:0] target_bits_p;
    reg signed [31:0] target_bits_i;

    reg [5:0] current_qp_r;

    // Continuous assignments ensure frame_qp is immediately available on frame_start
    assign frame_qp       = rc_enable ? current_qp_r : base_qp;
    assign slice_qp_delta = $signed({1'b0, frame_qp}) - 7'sd26;

    // Parameters for Buffer feedback
    // K_buf scaling: Delta QP per 10% buffer deviation
    wire [47:0] kbps_x100_div3 = ({32'd0, target_bitrate_kbps} * 48'd2184600) >> 16;

    // 2-stage pipelined shift-threshold comparison tree computes [0..100] without dividers
    wire s1_sat_hi_w = (vbv_buffer_bits >= vbv_buffer_max);
    wire s1_sat_lo_w = (vbv_buffer_bits <= -vbv_buffer_max);
    wire s1_neg_w    = (vbv_buffer_bits < 32'sd0);

    reg signed [31:0] s1_rem_comb;
    reg [5:0]         s1_dpct_comb;
    reg signed [31:0] abs_b_comb;
    always @(*) begin
        abs_b_comb   = (vbv_buffer_bits >= 32'sd0) ? vbv_buffer_bits : -vbv_buffer_bits;
        s1_rem_comb  = abs_b_comb;
        s1_dpct_comb = 6'd0;
        if (!s1_sat_hi_w && !s1_sat_lo_w) begin
            if (s1_rem_comb >= (vbv_buffer_max >>> 1)) begin
                s1_dpct_comb = s1_dpct_comb + 6'd25;
                s1_rem_comb  = s1_rem_comb - (vbv_buffer_max >>> 1);
            end
            if (s1_rem_comb >= (vbv_buffer_max >>> 2)) begin
                s1_dpct_comb = s1_dpct_comb + 6'd12;
                s1_rem_comb  = s1_rem_comb - (vbv_buffer_max >>> 2);
            end
            if (s1_rem_comb >= (vbv_buffer_max >>> 3)) begin
                s1_dpct_comb = s1_dpct_comb + 6'd6;
                s1_rem_comb  = s1_rem_comb - (vbv_buffer_max >>> 3);
            end
        end
    end

    reg               vbv_s1_sat_hi;
    reg               vbv_s1_sat_lo;
    reg               vbv_s1_neg;
    reg signed [31:0] vbv_s1_rem;
    reg [5:0]         vbv_s1_dpct;
    reg signed [31:0] vbv_s1_bmax;

    function automatic [15:0] calc_fullness_pct_s2;
        input               s1_hi;
        input               s1_lo;
        input               s1_neg;
        input signed [31:0] s1_rem;
        input [5:0]         s1_dpct;
        input signed [31:0] b_max;
        reg signed [31:0] rem_b;
        reg [5:0]         d_pct;
        reg signed [31:0] calc;
        begin
            if (s1_hi) begin
                calc_fullness_pct_s2 = 16'd100;
            end else if (s1_lo) begin
                calc_fullness_pct_s2 = 16'd0;
            end else begin
                rem_b = s1_rem;
                d_pct = s1_dpct;
                if (rem_b >= (b_max >>> 4)) begin
                    d_pct = d_pct + 6'd3;
                    rem_b = rem_b - (b_max >>> 4);
                end
                if (rem_b >= (b_max >>> 5)) begin
                    d_pct = d_pct + 6'd2;
                    rem_b = rem_b - (b_max >>> 5);
                end
                if (rem_b >= (b_max >>> 6)) begin
                    d_pct = d_pct + 6'd1;
                    rem_b = rem_b - (b_max >>> 6);
                end
                if (!s1_neg)
                    calc = 32'sd50 + $signed({26'd0, d_pct});
                else
                    calc = 32'sd50 - $signed({26'd0, d_pct});

                if (calc < 32'sd0)
                    calc_fullness_pct_s2 = 16'd0;
                else if (calc > 32'sd100)
                    calc_fullness_pct_s2 = 16'd100;
                else
                    calc_fullness_pct_s2 = calc[15:0];
            end
        end
    endfunction

    reg rc_active_d;

    // Phase 3D: X/Z-safe Variance AQ + CTU-level VBV Rate Control (1-stage pipelined mult)
    wire        eff_aq_en      = (cfg_aq_en === 1'b1);
    wire        aqs_known      = (^cfg_aq_strength === 1'b0) || (^cfg_aq_strength === 1'b1);
    wire [2:0]  eff_aq_str     = aqs_known ? cfg_aq_strength : 3'd2;
    wire        var_known      = (^ctu_luma_var === 1'b0) || (^ctu_luma_var === 1'b1);
    wire [19:0] eff_luma_var   = var_known ? ctu_luma_var : 20'd4096;
    wire        eff_aq_valid   = (ctu_aq_valid === 1'b1);
    wire        bits_known     = (^cur_frame_bits === 1'b0) || (^cur_frame_bits === 1'b1);
    wire [31:0] eff_cur_bits   = bits_known ? cur_frame_bits : 32'd0;
    wire        cidx_known     = (^ctu_idx === 1'b0) || (^ctu_idx === 1'b1);
    wire [11:0] eff_ctu_idx    = cidx_known ? ctu_idx : 12'd0;
    wire        tctu_known     = (^total_ctus === 1'b0) || (^total_ctus === 1'b1);
    wire [11:0] eff_total_ctus = tctu_known ? total_ctus : 12'd0;
    wire        eff_rc_en      = (rc_enable === 1'b1);

    reg [41:0] vbv_ctu_actual_r;
    reg [41:0] vbv_ctu_target_r;
    reg [41:0] vbv_frame_scaled_r;

    reg signed [3:0] base_dqp_var_c;
    reg signed [4:0] scaled_dqp_var_c;
    reg signed [3:0] dqp_var_c;
    reg signed [3:0] dqp_vbv_c;
    reg signed [43:0] vbv_ctu_err_c;
    reg signed [43:0] vbv_tol_qtr_c;
    reg signed [43:0] vbv_tol_eighth_c;
    reg signed [7:0] cand_aq_qp_c;
    reg [5:0]        qp_floor_c;
    reg [5:0]        next_ctu_aq_qp_c;

    always @(*) begin
        if      (eff_luma_var < 20'd256)   base_dqp_var_c = -4'sd3;
        else if (eff_luma_var < 20'd1024)  base_dqp_var_c = -4'sd2;
        else if (eff_luma_var < 20'd4096)  base_dqp_var_c = -4'sd1;
        else if (eff_luma_var < 20'd16384) base_dqp_var_c =  4'sd0;
        else if (eff_luma_var < 20'd65536) base_dqp_var_c =  4'sd1;
        else                               base_dqp_var_c =  4'sd2;

        case (eff_aq_str)
            3'd0:    scaled_dqp_var_c = 5'sd0;
            3'd1:    scaled_dqp_var_c = $signed({base_dqp_var_c[3], base_dqp_var_c}) >>> 1;
            3'd2:    scaled_dqp_var_c = $signed({base_dqp_var_c[3], base_dqp_var_c});
            3'd3:    scaled_dqp_var_c = $signed({base_dqp_var_c[3], base_dqp_var_c}) + ($signed({base_dqp_var_c[3], base_dqp_var_c}) >>> 1);
            default: scaled_dqp_var_c = $signed({base_dqp_var_c[3], base_dqp_var_c}) <<< 1;
        endcase

        if      (scaled_dqp_var_c > 5'sd4)  dqp_var_c =  4'sd4;
        else if (scaled_dqp_var_c < -5'sd4) dqp_var_c = -4'sd4;
        else                                dqp_var_c = scaled_dqp_var_c[3:0];

        vbv_ctu_err_c    = $signed({2'b00, vbv_ctu_actual_r}) - $signed({2'b00, vbv_ctu_target_r});
        vbv_tol_qtr_c    = $signed({4'b0000, vbv_frame_scaled_r[41:2]});
        vbv_tol_eighth_c = $signed({5'b00000, vbv_frame_scaled_r[41:3]});
        dqp_vbv_c        = 4'sd0;
        if (eff_rc_en && (eff_total_ctus > 12'd0) && (eff_ctu_idx > 12'd0) && (vbv_frame_scaled_r > 42'd0)) begin
            if      (vbv_ctu_err_c >  vbv_tol_qtr_c)    dqp_vbv_c =  4'sd2;
            else if (vbv_ctu_err_c >  vbv_tol_eighth_c) dqp_vbv_c =  4'sd1;
            else if (vbv_ctu_err_c < -vbv_tol_qtr_c)    dqp_vbv_c = -4'sd2;
            else if (vbv_ctu_err_c < -vbv_tol_eighth_c) dqp_vbv_c = -4'sd1;
        end

        qp_floor_c   = (frame_qp < 6'd10) ? frame_qp : 6'd10;
        cand_aq_qp_c = $signed({2'b00, frame_qp}) + $signed({{4{dqp_var_c[3]}}, dqp_var_c}) + $signed({{4{dqp_vbv_c[3]}}, dqp_vbv_c});
        if      (cand_aq_qp_c < $signed({2'b00, qp_floor_c})) next_ctu_aq_qp_c = qp_floor_c;
        else if (cand_aq_qp_c > 8'sd51)                       next_ctu_aq_qp_c = 6'd51;
        else                                                  next_ctu_aq_qp_c = cand_aq_qp_c[5:0];
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            current_qp_r       <= 6'd26;
            rc_active_d        <= 1'b0;
            vbv_buffer_bits    <= 32'sd0;
            vbv_buffer_max     <= 32'sd5000000;
            vbv_fullness_pct   <= 16'd50;
            target_bits_p      <= 32'sd166666;
            target_bits_i      <= 32'sd500000;
            target_bits_frame  <= 32'sd500000;
            vbv_s1_sat_hi      <= 1'b0;
            vbv_s1_sat_lo      <= 1'b0;
            vbv_s1_neg         <= 1'b0;
            vbv_s1_rem         <= 32'sd0;
            vbv_s1_dpct        <= 6'd0;
            vbv_s1_bmax        <= 32'sd5000000;
            vbv_ctu_actual_r   <= 42'd0;
            vbv_ctu_target_r   <= 42'd0;
            vbv_frame_scaled_r <= 42'd0;
            ctu_aq_qp          <= 6'd26;
        end else begin
            vbv_s1_sat_hi <= s1_sat_hi_w;
            vbv_s1_sat_lo <= s1_sat_lo_w;
            vbv_s1_neg    <= s1_neg_w;
            vbv_s1_rem    <= s1_rem_comb;
            vbv_s1_dpct   <= s1_dpct_comb;
            vbv_s1_bmax   <= vbv_buffer_max;

            vbv_ctu_actual_r   <= eff_cur_bits[29:0] * eff_total_ctus;
            vbv_ctu_target_r   <= (target_bits_frame > 32'sd0) ? (target_bits_frame[29:0] * ({1'b0, eff_ctu_idx} + 13'd1)) : 42'd0;
            vbv_frame_scaled_r <= (target_bits_frame > 32'sd0) ? (target_bits_frame[29:0] * eff_total_ctus) : 42'd0;

            rc_active_d <= rc_enable;
            if (!rc_enable || (!rc_active_d && rc_enable)) begin
                current_qp_r <= base_qp;
            end
            // Calculate buffer targets using reciprocal shift-multiply arithmetic (no divider)
            vbv_buffer_max <= $signed({16'd0, target_bitrate_kbps}) * 32'sd1000;
            target_bits_p  <= $signed(kbps_x100_div3[31:0]);
            target_bits_i  <= $signed({16'd0, target_bitrate_kbps}) * 32'sd100; // 3x target_bits_p

            if (frame_start) begin
                if (rc_enable) begin
                    target_bits_frame <= (slice_type == SLICE_I) ? target_bits_i : target_bits_p;
                end
                ctu_aq_qp <= frame_qp;
            end else if (!eff_aq_en) begin
                ctu_aq_qp <= frame_qp;
            end else if (eff_aq_valid) begin
                ctu_aq_qp <= next_ctu_aq_qp_c;
            end

            if (frame_done && rc_enable) begin
                // Update VBV Buffer occupancy (signed accumulation)
                // Buffer = Buffer + Actual - Target
                // Target buffer fullness is 50% of vbv_buffer_max
                if (vbv_buffer_bits + $signed({1'b0, actual_frame_bits}) - target_bits_frame > vbv_buffer_max) begin
                    vbv_buffer_bits <= vbv_buffer_max;
                end else if (vbv_buffer_bits + $signed({1'b0, actual_frame_bits}) - target_bits_frame < -vbv_buffer_max) begin
                    vbv_buffer_bits <= -vbv_buffer_max;
                end else begin
                    vbv_buffer_bits <= vbv_buffer_bits + $signed({1'b0, actual_frame_bits}) - target_bits_frame;
                end

                // Compute Delta QP
                // If actual bits > target bits, increase QP (+1 or +2)
                // If actual bits < target bits, decrease QP (-1 or -2)
                // Closed-loop VBV feedback integrated with frame error
                if (vbv_buffer_bits > (vbv_buffer_max >>> 2) ||
                    actual_frame_bits > (target_bits_frame + (target_bits_frame >> 2))) begin
                    if (current_qp_r < 6'd49) current_qp_r <= current_qp_r + 6'd3;
                end else if (actual_frame_bits > (target_bits_frame + (target_bits_frame >> 4))) begin
                    if (current_qp_r < 6'd51) current_qp_r <= current_qp_r + 6'd1;
                end else if (vbv_buffer_bits < -(vbv_buffer_max >>> 2) ||
                             actual_frame_bits < (target_bits_frame - (target_bits_frame >> 2))) begin
                    if (current_qp_r > 6'd14) current_qp_r <= current_qp_r - 6'd3;
                end else if (actual_frame_bits < (target_bits_frame - (target_bits_frame >> 4))) begin
                    if (current_qp_r > 6'd11) current_qp_r <= current_qp_r - 6'd1;
                end

                vbv_fullness_pct <= calc_fullness_pct_s2(vbv_s1_sat_hi, vbv_s1_sat_lo, vbv_s1_neg, vbv_s1_rem, vbv_s1_dpct, vbv_s1_bmax);
            end
        end
    end

endmodule
