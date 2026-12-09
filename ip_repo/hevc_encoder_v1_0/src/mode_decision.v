//=============================================================================
// mode_decision.v
// Top-Down Mode Decision & Fast Encoder Split (FEN=1)
//
// Function:
//   Evaluates Intra vs Inter (AMVP) vs Merge/Skip RD Cost for the current CU.
//   Provides immediate split_flag feedback to ctu_partitioner based on 
//   early-termination thresholds since the partitioner traverses Top-Down.
//   Omits: AMP, PCM, TransformSkip, RDOQ (as per HM Main10 RandomAccess config).
//
// Upgrade from baseline:
//   - Lagrangian λ(QP) cost model: Cost = Distortion + λ × EstBits
//   - Simplified merge evaluation (no MC, uses inter SAD + λ × merge_bits)
//   - Heuristic skip detection (merge_cost < QP-adaptive threshold)
//   - Quarter-pel MV support (12-bit MV from FME)
//=============================================================================

`include "parameter_pkg.vh"
`include "hevc_interfaces.vh"

module mode_decision #(
    parameter FAST_EARLY_CU_SPLIT = 0
)(
    input  wire                     clk,
    input  wire                     rst_n,

    //-------------------------------------------------------------------------
    // Interface with CTU Partitioner (Split Feedback)
    //-------------------------------------------------------------------------
    output reg                      split_valid,
    output reg                      split_flag,
    input  wire                     split_ready,
    
    //-------------------------------------------------------------------------
    // Inputs from PU/CU Splitter (Current CU to Evaluate)
    //-------------------------------------------------------------------------
    input  wire                     pu_valid,
    input  wire [6:0]               pu_size,       // 8, 16, 32, 64
    input  wire [1:0]               pu_depth,      // 0=64, 1=32, 2=16, 3=8
    input  wire [1:0]               slice_type,    // 0=B, 1=P, 2=I
    input  wire [5:0]               qp,
    input  wire [9:0]               poc,
    
    //-------------------------------------------------------------------------
    // Cost inputs from Intra Prediction (RMD) & MPM Context
    //-------------------------------------------------------------------------
    input  wire                     intra_cost_valid,
    input  wire [31:0]              intra_rd_cost,
    input  wire [5:0]               intra_best_mode, // 6-bit mode (0-34)
    input  wire [5:0]               mpm_cand0,
    input  wire [5:0]               mpm_cand1,
    input  wire [5:0]               mpm_cand2,

    //-------------------------------------------------------------------------
    // Cost inputs from Inter Prediction (FME — Quarter-Pel)
    //-------------------------------------------------------------------------
    input  wire                     inter_cost_valid,
    input  wire [31:0]              inter_rd_cost,
    input  wire signed [11:0]       inter_best_mv_x,  // Quarter-pel from FME
    input  wire signed [11:0]       inter_best_mv_y,
    
    //-------------------------------------------------------------------------
    // Merge Candidates (from inter_prediction / mvp_predictor)
    //-------------------------------------------------------------------------
    input  wire [4:0]               merge_cand_valid,  // 5-bit: one per candidate
    input  wire [`MV_TOTAL_BITS*5-1:0] merge_cand_mv_x_flat, // 12-bit × 5 (quarter-pel)
    input  wire [`MV_TOTAL_BITS*5-1:0] merge_cand_mv_y_flat, // 12-bit × 5 (quarter-pel)
    input  wire                     mc_merge_valid,    // Phase 2 G-17: True MC Merge winner valid
    input  wire [2:0]               mc_merge_idx_in,
    input  wire [31:0]              mc_merge_sad_in,

    // Phase 4B.2 optional 2-PU Sub-PU override (X/Z-safe: disables legacy rate add & merge fallback)
    input  wire                     inter_subpu_active,

    //-------------------------------------------------------------------------
    // Cost inputs from CABAC (Rate Estimation) - Simplified for FEN
    //-------------------------------------------------------------------------
    input  wire                     rate_cost_valid,
    input  wire [31:0]              est_bit_rate,

    //-------------------------------------------------------------------------
    // Control to trigger Intra/Inter engines
    //-------------------------------------------------------------------------
    output reg                      eval_intra_start,
    output reg                      eval_inter_start,
    
    //-------------------------------------------------------------------------
    // Final Decision Outputs (To downstream stages)
    //-------------------------------------------------------------------------
    output reg                      mode_valid,
    output reg  [31:0]              best_rd_cost,
    output reg                      best_is_intra,
    output reg  [5:0]               best_intra_mode,
    output reg  signed [11:0]       best_inter_mv_x,
    output reg  signed [11:0]       best_inter_mv_y,
    output reg                      best_merge_flag,
    output reg  [2:0]               best_merge_idx,
    output reg                      best_skip_flag,
    output wire [17:0]              lambda_motion_q8_out,

    // Phase 4C Bottom-Up Tree Mode & 64x64 Inter Skip (X/Z-safe for standalone unit TBs)
    input  wire                     tree_mode_en,
    input  wire                     tree_split_flag,
    input  wire                     cu64_skip_en_in,
    input  wire [2:0]               cu64_merge_idx_in,
    output wire [27:0]              lambda_mode_q8_out
);

    // SLICE TYPES (HEVC spec)
    localparam SLICE_B = 2'd0;
    localparam SLICE_P = 2'd1;
    localparam SLICE_I = 2'd2;

    // FSM States
    localparam [2:0]
        S_IDLE         = 3'd0,
        S_EVAL_ENGINES = 3'd1,
        S_WAIT_COSTS   = 3'd2,
        S_EVAL_MERGE   = 3'd3,
        S_COMPARE_MODE = 3'd4,
        S_DECIDE_SPLIT = 3'd5,
        S_DONE         = 3'd6;

    reg [2:0] state, next_state;
    
    // Latched inputs
    reg [6:0] cur_pu_size;
    reg [1:0] cur_pu_depth;
    reg [1:0] cur_slice_type;
    reg [5:0] cur_qp;
    reg [9:0] cur_poc;

    // RD Cost Registers
    reg [31:0] latched_intra_cost;
    reg [5:0]  latched_intra_mode;
    reg        intra_done;

    reg [31:0] latched_inter_cost;
    reg signed [11:0] latched_inter_mv_x;
    reg signed [11:0] latched_inter_mv_y;
    reg        inter_done;

    // Merge evaluation registers
    reg [31:0] best_merge_cost;
    reg [2:0]  best_merge_cand;
    reg signed [11:0] best_merge_mv_x;
    reg signed [11:0] best_merge_mv_y;
    reg        merge_evaluated;
    reg        latched_mc_mrg_valid;
    reg [2:0]  latched_mc_mrg_idx;
    reg [31:0] latched_mc_mrg_sad;
    wire       eff_subpu_active = (inter_subpu_active === 1'b1);
`ifdef SYNTHESIS
    wire       eff_tree_mode     = tree_mode_en;
    wire       eff_tree_split    = tree_split_flag;
    wire       eff_cu64_skip     = cu64_skip_en_in;
    wire [2:0] eff_cu64_mrg_idx  = cu64_merge_idx_in;
    wire [5:0] eff_in_qp         = qp;
`else
    wire       eff_tree_mode     = (tree_mode_en === 1'b1);
    wire       eff_tree_split    = (tree_split_flag === 1'b1);
    wire       eff_cu64_skip     = (cu64_skip_en_in === 1'b1);
    wire [2:0] eff_cu64_mrg_idx  = ((^cu64_merge_idx_in === 1'b0) || (^cu64_merge_idx_in === 1'b1)) ? cu64_merge_idx_in : 3'd0;
    wire [5:0] eff_in_qp         = ((^qp === 1'b0) || (^qp === 1'b1)) ? qp : 6'd32;
`endif
    reg        cur_tree_mode, cur_tree_split, cur_cu64_skip;
    reg [2:0]  cur_cu64_mrg_idx;

    //=========================================================================
    // Advanced Lagrangian Lambda Engine & CABAC Rate Estimator
    //=========================================================================
    wire [27:0] lambda_mode_q8;
    wire [17:0] lambda_motion_q8;
    wire [27:0] lambda_chroma_q8;

    lambda_calc u_lambda_calc (
        .qp             ((state == S_IDLE) ? eff_in_qp : cur_qp),
        .lambda_mode    (lambda_mode_q8),
        .lambda_motion  (lambda_motion_q8),
        .lambda_chroma  (lambda_chroma_q8)
    );
    assign lambda_motion_q8_out = lambda_motion_q8;
    assign lambda_mode_q8_out   = lambda_mode_q8;

    // Rate Estimators for Intra, Merge, and AMVP (X/Z-safe MPM defaults)
    wire       mpm0_known    = (^mpm_cand0 === 1'b0) || (^mpm_cand0 === 1'b1);
    wire       mpm1_known    = (^mpm_cand1 === 1'b0) || (^mpm_cand1 === 1'b1);
    wire       mpm2_known    = (^mpm_cand2 === 1'b0) || (^mpm_cand2 === 1'b1);
    wire [5:0] eff_mpm_cand0 = mpm0_known ? mpm_cand0 : 6'd0;
    wire [5:0] eff_mpm_cand1 = mpm1_known ? mpm_cand1 : 6'd1;
    wire [5:0] eff_mpm_cand2 = mpm2_known ? mpm_cand2 : 6'd26;

    // Latched MPM candidates and 1-cycle cost-rate pipeline registers (180 MHz timing closure)
    reg [5:0]  lat_mpm_cand0, lat_mpm_cand1, lat_mpm_cand2;
    reg        intra_cap_v1, inter_cap_v1;
    reg [31:0] intra_rd_cost_s1, inter_rd_cost_s1;
    reg [7:0]  intra_rate_bits_s1, amvp_rate_bits_s1;

    wire [15:0] intra_est_rate_q8;
    rate_estimator u_rate_est_intra (
        .is_intra       (1'b1),
        .is_merge       (1'b0),
        .is_skip        (1'b0),
        .intra_mode     (intra_best_mode),
        .mpm_cand0      (lat_mpm_cand0),
        .mpm_cand1      (lat_mpm_cand1),
        .mpm_cand2      (lat_mpm_cand2),
        .merge_idx      (3'd0),
        .mvd_x          (12'd0),
        .mvd_y          (12'd0),
        .est_rate_bits  (intra_est_rate_q8)
    );

    wire [15:0] merge_est_rate_q8 [0:4];
    genvar gi_r;
    generate
        for (gi_r = 0; gi_r < 5; gi_r = gi_r + 1) begin : gen_merge_rate
            rate_estimator u_rate_est_merge (
                .is_intra       (1'b0),
                .is_merge       (1'b1),
                .is_skip        (1'b0),
                .intra_mode     (6'd0),
                .mpm_cand0      (6'd0),
                .mpm_cand1      (6'd0),
                .mpm_cand2      (6'd0),
                .merge_idx      (gi_r[2:0]),
                .mvd_x          (12'd0),
                .mvd_y          (12'd0),
                .est_rate_bits  (merge_est_rate_q8[gi_r])
            );
        end
    endgenerate

    wire [15:0] amvp_est_rate_q8;
    rate_estimator u_rate_est_amvp (
        .is_intra       (1'b0),
        .is_merge       (1'b0),
        .is_skip        (1'b0),
        .intra_mode     (6'd0),
        .mpm_cand0      (6'd0),
        .mpm_cand1      (6'd0),
        .mpm_cand2      (6'd0),
        .merge_idx      (3'd0),
        .mvd_x          (inter_best_mv_x),
        .mvd_y          (inter_best_mv_y),
        .est_rate_bits  (amvp_est_rate_q8)
    );

    // Rate cost in distortion units (pipelined through *_rate_bits_s1)
    wire [31:0] lambda_intra_rate_cost = (lambda_mode_q8 * intra_rate_bits_s1) >> 8;
    wire [31:0] lambda_amvp_rate_cost  = (lambda_mode_q8 * amvp_rate_bits_s1)  >> 8;

    //=========================================================================
    // Split Threshold — Lambda Adaptive
    //=========================================================================
    wire [31:0] split_threshold = (cur_pu_depth == 2'd0) ? (32'd250000 + (lambda_mode_q8 >> 4)) :
                                  (cur_pu_depth == 2'd1) ? (32'd60000  + (lambda_mode_q8 >> 5)) :
                                  (cur_pu_depth == 2'd2) ? (32'd15000  + (lambda_mode_q8 >> 6)) :
                                                           32'hFFFFFFFF;

    wire [31:0] split_threshold_scaled = (cur_pu_depth == 2'd3) ? 32'hFFFFFFFF :
                                         (split_threshold + (split_threshold >> 1));
    wire [31:0] eff_split_threshold    = FAST_EARLY_CU_SPLIT ? split_threshold_scaled : split_threshold;

    //=========================================================================
    // Merge candidate extraction
    //=========================================================================
    localparam MV_W = `MV_TOTAL_BITS; // 12 (quarter-pel)
    wire signed [MV_W-1:0] merge_mv_x [0:4];
    wire signed [MV_W-1:0] merge_mv_y [0:4];
    
    genvar gi;
    generate
        for (gi = 0; gi < 5; gi = gi + 1) begin : gen_merge_extract
            assign merge_mv_x[gi] = merge_cand_mv_x_flat[gi*MV_W +: MV_W];
            assign merge_mv_y[gi] = merge_cand_mv_y_flat[gi*MV_W +: MV_W];
        end
    endgenerate

    // =========================================================================
    // Merge Evaluation — Simplified (No MC)
    // For each valid merge candidate, compute:
    //   merge_rd_cost = inter_distortion + λ × MERGE_EST_BITS
    // The distortion is approximated as latched_inter_cost (SAD from FME).
    // This works because merge MVs are spatially correlated with the AMVP result.
    //
    // We compare merge_rd_cost against amvp_rd_cost to decide merge vs AMVP.
    // merge always wins on rate (3 bits < 12 bits) when distortion is equal.
    // =========================================================================
    // Conservative QP-adaptive skip threshold in 10-bit full-CU SAD units:
    // lambda_motion_q8 = 2 * 10b_lambda_SAD * 256 -> (cu_area * lambda_motion_q8) >> 11
    // eliminates multiplier cleanly (2.4..13.6 10-bit SAD/pel across QP 22..37)
    wire [31:0] skip_thresh = (cur_pu_size == 7'd8)  ? {19'd0, lambda_motion_q8[17:5]} :
                              (cur_pu_size == 7'd16) ? {17'd0, lambda_motion_q8[17:3]} :
                              (cur_pu_size == 7'd32) ? {15'd0, lambda_motion_q8[17:1]} :
                                                       {13'd0, lambda_motion_q8[17:0], 1'b0};

    reg [2:0] merge_scan_idx;
    reg [31:0] cur_merge_cost;
    wire merge_scan_done = (merge_scan_idx == 3'd5) || 
                           (merge_scan_idx > 3'd0 && !merge_cand_valid[merge_scan_idx - 1]);

    // FSM State Register
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
        end else begin
            state <= next_state;
        end
    end

    // FSM Next State Logic
    always @(*) begin
        next_state = state;
        case (state)
            S_IDLE: begin
                if (pu_valid) begin
                    if (((pu_depth == 2'd0) && (!eff_tree_mode || (slice_type == SLICE_I) || eff_cu64_skip)) ||
                        (eff_tree_mode && eff_tree_split))
                        next_state = S_DECIDE_SPLIT;
                    else
                        next_state = S_EVAL_ENGINES;
                end
            end
            
            S_EVAL_ENGINES: begin
                next_state = S_WAIT_COSTS;
            end
            
            S_WAIT_COSTS: begin
                if (cur_slice_type == SLICE_I) begin
                    if (intra_done) next_state = S_COMPARE_MODE;
                end else begin
                    if (intra_done && inter_done) next_state = S_EVAL_MERGE;
                end
            end
            
            S_EVAL_MERGE: begin
                if (eff_subpu_active || latched_mc_mrg_valid || merge_scan_done) next_state = S_COMPARE_MODE;
            end

            S_COMPARE_MODE: begin
                next_state = S_DECIDE_SPLIT;
            end
            
            S_DECIDE_SPLIT: begin
                if (split_ready) next_state = S_DONE;
            end
            
            S_DONE: begin
                next_state = S_IDLE;
            end
            
            default: next_state = S_IDLE;
        endcase
    end

    // FSM Outputs & Datapath
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            split_valid        <= 1'b0;
            split_flag         <= 1'b0;
            eval_intra_start   <= 1'b0;
            eval_inter_start   <= 1'b0;
            mode_valid         <= 1'b0;
            
            intra_done         <= 1'b0;
            inter_done         <= 1'b0;
            merge_evaluated    <= 1'b0;
            
            latched_intra_cost <= 32'hFFFFFFFF;
            latched_intra_mode <= 6'd0;
            latched_inter_cost <= 32'hFFFFFFFF;
            latched_inter_mv_x <= 12'sd0;
            latched_inter_mv_y <= 12'sd0;
            best_rd_cost       <= 32'hFFFFFFFF;
            best_merge_cost    <= 32'hFFFFFFFF;
            lat_mpm_cand0      <= 6'd0;
            lat_mpm_cand1      <= 6'd1;
            lat_mpm_cand2      <= 6'd26;
            intra_cap_v1       <= 1'b0;
            inter_cap_v1       <= 1'b0;
            intra_rd_cost_s1   <= 32'd0;
            inter_rd_cost_s1   <= 32'd0;
            intra_rate_bits_s1 <= 8'd0;
            amvp_rate_bits_s1  <= 8'd0;
            
            cur_pu_size        <= 7'd0;
            cur_pu_depth       <= 2'd0;
            cur_slice_type     <= 2'd0;
            cur_qp             <= 6'd32;
            
            merge_scan_idx     <= 3'd0;
            latched_mc_mrg_valid <= 1'b0;
            latched_mc_mrg_idx   <= 3'd0;
            latched_mc_mrg_sad   <= 32'hFFFFFFFF;
            
            best_merge_flag    <= 1'b0;
            best_merge_idx     <= 3'd0;
            best_skip_flag     <= 1'b0;
            cur_tree_mode      <= 1'b0;
            cur_tree_split     <= 1'b0;
            cur_cu64_skip      <= 1'b0;
            cur_cu64_mrg_idx   <= 3'd0;
        end else begin
            // Default pulse clears
            eval_intra_start <= 1'b0;
            eval_inter_start <= 1'b0;
            mode_valid       <= 1'b0;
            split_valid      <= 1'b0;

            // Capture costs dynamically with 1-cycle rate-multiply pipeline (180 MHz timing)
            if (intra_cost_valid) begin
                intra_rd_cost_s1   <= intra_rd_cost;
                latched_intra_mode <= intra_best_mode;
                intra_rate_bits_s1 <= intra_est_rate_q8[15:8];
                intra_cap_v1       <= 1'b1;
            end
            if (intra_cap_v1) begin
                latched_intra_cost <= (intra_rd_cost_s1 >= 32'hFFFF0000) ? 32'hFFFFFFFF : (intra_rd_cost_s1 + lambda_intra_rate_cost);
                intra_done         <= 1'b1;
                intra_cap_v1       <= 1'b0;
            end
            if (inter_cost_valid) begin
                inter_rd_cost_s1     <= inter_rd_cost;
                latched_inter_mv_x   <= inter_best_mv_x;
                latched_inter_mv_y   <= inter_best_mv_y;
                latched_mc_mrg_valid <= !eff_subpu_active && (mc_merge_valid === 1'b1);
                latched_mc_mrg_idx   <= (^mc_merge_idx_in === 1'bx) ? 3'd0 : mc_merge_idx_in;
                latched_mc_mrg_sad   <= (^mc_merge_sad_in === 1'bx) ? 32'hFFFFFFFF : mc_merge_sad_in;
                amvp_rate_bits_s1    <= eff_subpu_active ? 8'd0 : amvp_est_rate_q8[15:8];
                inter_cap_v1         <= 1'b1;
            end
            if (inter_cap_v1) begin
                latched_inter_cost <= (inter_rd_cost_s1 >= 32'hFFFF0000) ? 32'hFFFFFFFF : (inter_rd_cost_s1 + lambda_amvp_rate_cost);
                inter_done         <= 1'b1;
                inter_cap_v1       <= 1'b0;
            end

            case (state)
                S_IDLE: begin
                    if (pu_valid) begin
                        cur_pu_size    <= pu_size;
                        cur_pu_depth   <= pu_depth;
                        cur_slice_type <= slice_type;
                        cur_qp         <= qp;
                        cur_poc        <= poc;
                        intra_done     <= 1'b0;
                        inter_done     <= 1'b0;
                        intra_cap_v1   <= 1'b0;
                        inter_cap_v1   <= 1'b0;
                        lat_mpm_cand0  <= eff_mpm_cand0;
                        lat_mpm_cand1  <= eff_mpm_cand1;
                        lat_mpm_cand2  <= eff_mpm_cand2;
                        merge_evaluated<= 1'b0;
                        latched_intra_cost <= 32'hFFFFFFFF;
                        latched_inter_cost <= 32'hFFFFFFFF;
                        latched_inter_mv_x <= 12'd0;
                        latched_inter_mv_y <= 12'd0;
                        latched_mc_mrg_valid <= 1'b0;
                        latched_mc_mrg_idx   <= 3'd0;
                        latched_mc_mrg_sad   <= 32'hFFFFFFFF;
                        best_merge_cost    <= 32'hFFFFFFFF;
                        best_merge_mv_x    <= 12'd0;
                        best_merge_mv_y    <= 12'd0;
                        merge_scan_idx     <= 3'd0;
                        cur_tree_mode      <= eff_tree_mode;
                        cur_tree_split     <= eff_tree_split;
                        cur_cu64_skip      <= (pu_depth == 2'd0) && eff_cu64_skip;
                        cur_cu64_mrg_idx   <= eff_cu64_mrg_idx;
                        if (pu_depth == 2'd0) begin
                            if (eff_cu64_skip) begin
                                best_rd_cost    <= 32'd0;
                                best_is_intra   <= 1'b0;
                                best_intra_mode <= 6'd0;
                                best_inter_mv_x <= 12'd0;
                                best_inter_mv_y <= 12'd0;
                                best_merge_flag <= 1'b1;
                                best_merge_idx  <= eff_cu64_mrg_idx;
                                best_skip_flag  <= 1'b1;
                            end else begin
                                best_rd_cost    <= 32'hFFFFFFFF;
                                best_is_intra   <= 1'b1;
                                best_intra_mode <= 6'd0;
                                best_inter_mv_x <= 12'd0;
                                best_inter_mv_y <= 12'd0;
                                best_merge_flag <= 1'b0;
                                best_merge_idx  <= 3'd0;
                                best_skip_flag  <= 1'b0;
                            end
                        end
                    end
                end

                S_EVAL_ENGINES: begin
                    if ((cur_pu_depth == 2'd0) && (cur_slice_type != SLICE_I)) begin
                        intra_done       <= 1'b1;
                        eval_inter_start <= 1'b1;
                    end else begin
                        eval_intra_start <= 1'b1;
                        if (cur_slice_type != SLICE_I) begin
                            eval_inter_start <= 1'b1;
                        end else begin
                            inter_done <= 1'b1;
                        end
                    end
                    // synthesis translate_off
`ifndef QUIET_SIM
                    $display("Time=%0t: [MODE_DECISION] S_EVAL_ENGINES: slice=%0d eval_intra=1 eval_inter=%0b",
                             $time, cur_slice_type, (cur_slice_type != SLICE_I));
`endif
                    // synthesis translate_on
                end

                S_EVAL_MERGE: begin
                    if (eff_subpu_active) begin
                        merge_evaluated <= 1'b0;
                    end else if (latched_mc_mrg_valid) begin
                        best_merge_cost <= (latched_mc_mrg_sad < 32'hFFFF0000) ?
                                           (latched_mc_mrg_sad + ((lambda_mode_q8 * merge_est_rate_q8[latched_mc_mrg_idx][15:8]) >> 8)) :
                                           32'hFFFFFFFF;
                        best_merge_cand <= latched_mc_mrg_idx;
                        best_merge_mv_x <= merge_mv_x[latched_mc_mrg_idx];
                        best_merge_mv_y <= merge_mv_y[latched_mc_mrg_idx];
                        merge_evaluated <= 1'b1;
                    end else begin
                        // Legacy fallback for standalone TBs without MC Merge RDO
                        if (!merge_scan_done) begin
                            if (merge_cand_valid[merge_scan_idx]) begin
                                cur_merge_cost = (inter_rd_cost < 32'hFFFF0000) ?
                                                 (inter_rd_cost + ((lambda_mode_q8 * merge_est_rate_q8[merge_scan_idx][15:8]) >> 8)) :
                                                 32'hFFFFFFFF;

                                if (cur_merge_cost < best_merge_cost) begin
                                    best_merge_cost <= cur_merge_cost;
                                    best_merge_cand <= merge_scan_idx;
                                    best_merge_mv_x <= merge_mv_x[merge_scan_idx];
                                    best_merge_mv_y <= merge_mv_y[merge_scan_idx];
                                end
                            end
                            merge_scan_idx <= merge_scan_idx + 3'd1;
                        end
                        merge_evaluated <= 1'b1;
                    end
                end

                S_COMPARE_MODE: begin
                    // Three-way comparison: Intra vs AMVP-Inter vs Merge (w/ conservative cu_skip_flag)
                    if (cur_slice_type == SLICE_I) begin
                        best_is_intra   <= 1'b1;
                        best_rd_cost    <= latched_intra_cost;
                        best_intra_mode <= latched_intra_mode;
                        best_merge_flag <= 1'b0;
                        best_skip_flag  <= 1'b0;
                    end else if (merge_evaluated && (best_merge_cost <= latched_inter_cost) &&
                                 (best_merge_cost <= latched_intra_cost)) begin
                        best_is_intra   <= 1'b0;
                        best_rd_cost    <= best_merge_cost;
                        best_inter_mv_x <= best_merge_mv_x;
                        best_inter_mv_y <= best_merge_mv_y;
                        best_merge_flag <= 1'b1;
                        best_merge_idx  <= best_merge_cand;
                        best_skip_flag  <= latched_mc_mrg_valid && (latched_mc_mrg_sad <= skip_thresh);
                    end else if ((cur_pu_depth != 2'd0) && (latched_intra_cost <= latched_inter_cost)) begin
                        best_is_intra   <= 1'b1;
                        best_rd_cost    <= latched_intra_cost;
                        best_intra_mode <= latched_intra_mode;
                        best_merge_flag <= 1'b0;
                        best_skip_flag  <= 1'b0;
                    end else begin
                        best_is_intra   <= 1'b0;
                        best_rd_cost    <= latched_inter_cost;
                        best_inter_mv_x <= latched_inter_mv_x;
                        best_inter_mv_y <= latched_inter_mv_y;
                        best_merge_flag <= 1'b0;
                        best_skip_flag  <= 1'b0;
                    end
                end

                S_DECIDE_SPLIT: begin
                    split_valid <= 1'b1;
                    mode_valid  <= 1'b1;
                    
                    // Fast Encoder Decision Logic
                    if (cur_pu_depth == 2'd3) begin
                        // Max depth (8x8) MUST be a leaf
                        split_flag <= 1'b0;
                    end else if (cur_pu_depth == 2'd0) begin
                        if (cur_slice_type == SLICE_I)
                            split_flag <= 1'b1;
                        else if (cur_tree_mode)
                            split_flag <= cur_tree_split;
                        else
                            split_flag <= cur_cu64_skip ? 1'b0 : 1'b1;
                    end else if (cur_tree_mode) begin
                        split_flag <= cur_tree_split;
                    end else if (best_rd_cost >= 32'hFFFF0000) begin
                        // Invalid or saturated cost forces split
                        split_flag <= 1'b1;
                    end else if (best_rd_cost > eff_split_threshold) begin
                        // Cost is too high, split quadtree deeper
                        split_flag <= 1'b1;
                    end else begin
                        // Cost is acceptable, early termination (FEN=1)
                        split_flag <= 1'b0;
                    end
                    // synthesis translate_off
`ifndef QUIET_SIM
                    $display("Time=%0t: [MODE_DECISION] POC=%0d SLICE=%0d SIZE=%0d INTRA=%0d INTER=%0d MERGE=%0d BEST=%s MRG=%b SKIP=%b SPLIT=%b", 
                              $time, cur_poc, cur_slice_type, cur_pu_size, 
                              latched_intra_cost, latched_inter_cost, best_merge_cost,
                              best_is_intra ? "INTRA" : (best_merge_flag ? "MERGE" : "AMVP"),
                              best_merge_flag, best_skip_flag,
                              (best_rd_cost < 32'hFFFF0000 && best_rd_cost > split_threshold));
`endif
                    // synthesis translate_on
                end
            endcase
        end
    end

endmodule
