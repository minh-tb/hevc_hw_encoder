//=============================================================================
// tb_intra_rmd_35mode.sv
// Phase 2 Workstream 2A (G-12) Unit Testbench for rtl/intra/intra_rmd.v
//
// Verifies:
//   1. 8x8 fine negative-angle directional mode (15) + angular Chroma DM (dir=15)
//   2. 16x16 fine negative-angle directional mode (21)
//   3. 32x32 2x2-subsampled coarse -> Catch #1 full-res coarse-winner re-eval (mode 6)
//   4. MPM Lagrangian cost tie-breaker (mpm0 beats non-MPM with lambda > 0)
//   5. 32x32 Strong Intra Smoothing bilinear mode-0/planar path
//=============================================================================

`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_intra_rmd_35mode #(parameter W=10);
    localparam [1:0] DEPTH_CODE = (W-8)/2;
    // Translate all samples together to exercise high bits without changing costs.
    localparam integer BIAS = W==12 ? 3072 : 0;

    logic clk;
    logic rst_n;
    logic start;
    logic [5:0] pu_x, pu_y;
    logic [2:0] pu_size_log2;

    wire [11:0] orig_rd_addr;
    wire        rmd_active;
    logic [W-1:0] orig_rd_data;

    wire [9:0]  orig_c_rd_addr;
    logic [W-1:0] orig_u_rd_data, orig_v_rd_data;

    logic       ref_valid;
    logic [W-1:0] ref_sample, ref_sample_u, ref_sample_v;
    logic [7:0] ref_idx;
    logic       ref_last;

    logic [5:0]  mpm_cand0, mpm_cand1, mpm_cand2;
    logic [17:0] lambda_motion_q8;
    logic        cfg_full_35_en;

    wire        rmd_done;
    wire [5:0]  best_mode;
    wire [31:0] best_cost;
    wire [2:0]  best_chroma_pred_mode;
    wire [5:0]  best_chroma_dir;

    int total_errors = 0;

    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    logic [W-1:0] orig_y_mem [0:63][0:63];
    logic [W-1:0] orig_u_mem [0:31][0:31];
    logic [W-1:0] orig_v_mem [0:31][0:31];

    always @(posedge clk) begin
        if (rmd_active) begin
            orig_rd_data   <= orig_y_mem[orig_rd_addr[11:6]][orig_rd_addr[5:0]];
            orig_u_rd_data <= orig_u_mem[orig_c_rd_addr[9:5]][orig_c_rd_addr[4:0]];
            orig_v_rd_data <= orig_v_mem[orig_c_rd_addr[9:5]][orig_c_rd_addr[4:0]];
        end else begin
            orig_rd_data   <= 10'd0;
            orig_u_rd_data <= 10'd0;
            orig_v_rd_data <= 10'd0;
        end
    end

    intra_rmd #(.PIXEL_WIDTH(W)) dut (.depth_code(DEPTH_CODE),
        .clk                   (clk),
        .rst_n                 (rst_n),
        .start                 (start),
        .pu_x                  (pu_x),
        .pu_y                  (pu_y),
        .pu_size_log2          (pu_size_log2),
        .orig_rd_addr          (orig_rd_addr),
        .rmd_active            (rmd_active),
        .orig_rd_data          (orig_rd_data),
        .orig_c_rd_addr        (orig_c_rd_addr),
        .orig_u_rd_data        (orig_u_rd_data),
        .orig_v_rd_data        (orig_v_rd_data),
        .ref_valid             (ref_valid),
        .ref_sample            (ref_sample),
        .ref_idx               (ref_idx),
        .ref_last              (ref_last),
        .ref_sample_u          (ref_sample_u),
        .ref_sample_v          (ref_sample_v),
        .mpm_cand0             (mpm_cand0),
        .mpm_cand1             (mpm_cand1),
        .mpm_cand2             (mpm_cand2),
        .lambda_motion_q8      (lambda_motion_q8),
        .cfg_full_35_en        (cfg_full_35_en),
        .rmd_done              (rmd_done),
        .best_mode             (best_mode),
        .best_cost             (best_cost),
        .best_chroma_pred_mode (best_chroma_pred_mode),
        .best_chroma_dir       (best_chroma_dir)
    );

    // Exact SV angular reference predictor (matches intra_angular.v + ref_sample_filter.v)
    function automatic int sv_pred_angle(input int mode);
        case (mode)
            2:  return 32;  3:  return 26;  4:  return 21;  5:  return 17;
            6:  return 13;  7:  return 9;   8:  return 5;   9:  return 2;
            10: return 0;   11: return -2;  12: return -5;  13: return -9;
            14: return -13; 15: return -17; 16: return -21; 17: return -26;
            18: return -32; 19: return -26; 20: return -21; 21: return -17;
            22: return -13; 23: return -9;  24: return -5;  25: return -2;
            26: return 0;   27: return 2;   28: return 5;   29: return 9;
            30: return 13;  31: return 17;  32: return 21;  33: return 26;
            34: return 32;
            default: return 0;
        endcase
    endfunction

    function automatic int sv_inv_angle(input int mode);
        case (mode)
            11, 25: return 4096;
            12, 24: return 1638;
            13, 23: return 910;
            14, 22: return 630;
            15, 21: return 482;
            16, 20: return 390;
            17, 19: return 315;
            18:     return 256;
            default: return 0;
        endcase
    endfunction

    function automatic bit sv_uses_flt(input int sz_log2, input int mode);
        int dv, dh, md, th;
        if (mode == 1 || sz_log2 <= 2) return 1'b0;
        if (mode == 0) return 1'b1;
        th = (sz_log2 == 3) ? 7 : (sz_log2 == 4) ? 1 : 0;
        dv = (mode >= 26) ? (mode - 26) : (26 - mode);
        dh = (mode >= 10) ? (mode - 10) : (10 - mode);
        md = (dv < dh) ? dv : dh;
        return (md > th);
    endfunction

    task automatic synthesize_ang_block(
        input int sz_log2,
        input int target_mode,
        input int chroma_mode,
        input int ref_raw[0:128],
        input int ref_u_raw[0:64],
        input int ref_v_raw[0:64],
        input int px,
        input int py
    );
        int N, N_C;
        int ref_flt[0:128];
        int ref_main[0:64], ref_side[0:64], ref_ext[0:96];
        int ref_u_main[0:32], ref_u_side[0:32], ref_u_ext[0:64];
        int ref_v_main[0:32], ref_v_side[0:32], ref_v_ext[0:64];
        bit is_vert, flt, is_vert_c;
        int ang, inva, ang_c, inva_c;
        bit strong_en;
        int dc_top, dc_left, a_t, a_l;

        N   = 1 << sz_log2;
        N_C = N >> 1;

        // Filter reference samples matching ref_sample_filter.v
        for (int i = 0; i <= 4*N; i++) begin
            if (i == 2*N || i == 4*N) ref_flt[i] = ref_raw[i];
            else if (i == 0) ref_flt[0] = (ref_raw[1] + 2*ref_raw[0] + ref_raw[2*N+1] + 2) >> 2;
            else if (i == 2*N+1) ref_flt[i] = (ref_raw[0] + 2*ref_raw[i] + ref_raw[i+1] + 2) >> 2;
            else ref_flt[i] = (ref_raw[i-1] + 2*ref_raw[i] + ref_raw[i+1] + 2) >> 2;
        end
        dc_top  = ref_raw[2*N] + ref_raw[0] - 2*ref_raw[N];
        dc_left = ref_raw[4*N] + ref_raw[0] - 2*ref_raw[3*N];
        a_t = (dc_top < 0) ? -dc_top : dc_top;
        a_l = (dc_left < 0) ? -dc_left : dc_left;
        strong_en = (sz_log2 == 5) && (a_t < 32) && (a_l < 32);
        if (strong_en) begin
            ref_flt[0] = ref_raw[0];
            for (int i = 1; i <= 64; i++) begin
                ref_flt[i]    = ref_raw[0] + (((ref_raw[64]  - ref_raw[0]) * i + 32) >>> 6);
                ref_flt[64+i] = ref_raw[0] + (((ref_raw[128] - ref_raw[0]) * i + 32) >>> 6);
            end
        end

        flt     = sv_uses_flt(sz_log2, target_mode);
        is_vert = (target_mode >= 18);
        ang     = sv_pred_angle(target_mode);
        inva    = sv_inv_angle(target_mode);

        for (int i = 0; i <= 2*N; i++) begin
            if (is_vert) begin
                ref_main[i] = (i == 0) ? (flt ? ref_flt[0] : ref_raw[0]) : (flt ? ref_flt[i] : ref_raw[i]);
                ref_side[i] = (i == 0) ? (flt ? ref_flt[0] : ref_raw[0]) : (flt ? ref_flt[2*N+i] : ref_raw[2*N+i]);
            end else begin
                ref_main[i] = (i == 0) ? (flt ? ref_flt[0] : ref_raw[0]) : (flt ? ref_flt[2*N+i] : ref_raw[2*N+i]);
                ref_side[i] = (i == 0) ? (flt ? ref_flt[0] : ref_raw[0]) : (flt ? ref_flt[i] : ref_raw[i]);
            end
            ref_ext[32+i] = ref_main[i];
        end
        if (ang < 0) begin
            for (int k = 0; k < N; k++) begin
                int sidx = ((k + 1) * inva + 128) >> 8;
                if (sidx > 2*N) sidx = 2*N;
                ref_ext[31 - k] = ref_side[sidx];
            end
        end

        for (int y = 0; y < N; y++) begin
            for (int x = 0; x < N; x++) begin
                int drv = is_vert ? y : x;
                int sel = is_vert ? x : y;
                int dp  = (drv + 1) * ang;
                int id  = dp >>> 5;
                int fr  = dp & 31;
                int bi  = 33 + sel + id;
                int b1  = (bi + 1 > 32 + 2*N) ? (32 + 2*N) : (bi + 1);
                int pv;
                if (fr == 0) pv = ref_ext[bi];
                else         pv = ((32 - fr) * ref_ext[bi] + fr * ref_ext[b1] + 16) >> 5;
                orig_y_mem[py + y][px + x] = pv[W-1:0];
            end
        end

        // Chroma angular generation (unfiltered refs)
        is_vert_c = (chroma_mode >= 18);
        ang_c     = sv_pred_angle(chroma_mode);
        inva_c    = sv_inv_angle(chroma_mode);
        for (int i = 0; i <= 2*N_C; i++) begin
            if (is_vert_c) begin
                ref_u_main[i] = (i == 0) ? ref_u_raw[0] : ref_u_raw[i];
                ref_u_side[i] = (i == 0) ? ref_u_raw[0] : ref_u_raw[2*N_C+i];
                ref_v_main[i] = (i == 0) ? ref_v_raw[0] : ref_v_raw[i];
                ref_v_side[i] = (i == 0) ? ref_v_raw[0] : ref_v_raw[2*N_C+i];
            end else begin
                ref_u_main[i] = (i == 0) ? ref_u_raw[0] : ref_u_raw[2*N_C+i];
                ref_u_side[i] = (i == 0) ? ref_u_raw[0] : ref_u_raw[i];
                ref_v_main[i] = (i == 0) ? ref_v_raw[0] : ref_v_raw[2*N_C+i];
                ref_v_side[i] = (i == 0) ? ref_v_raw[0] : ref_v_raw[i];
            end
            ref_u_ext[32+i] = ref_u_main[i];
            ref_v_ext[32+i] = ref_v_main[i];
        end
        if (ang_c < 0) begin
            for (int k = 0; k < N_C; k++) begin
                int sidx = ((k + 1) * inva_c + 128) >> 8;
                if (sidx > 2*N_C) sidx = 2*N_C;
                ref_u_ext[31 - k] = ref_u_side[sidx];
                ref_v_ext[31 - k] = ref_v_side[sidx];
            end
        end
        for (int y = 0; y < N_C; y++) begin
            for (int x = 0; x < N_C; x++) begin
                int drv = is_vert_c ? y : x;
                int sel = is_vert_c ? x : y;
                int dp  = (drv + 1) * ang_c;
                int id  = dp >>> 5;
                int fr  = dp & 31;
                int bi  = 33 + sel + id;
                int b1  = (bi + 1 > 32 + 2*N_C) ? (32 + 2*N_C) : (bi + 1);
                int pu_val = (fr == 0) ? ref_u_ext[bi] : (((32 - fr) * ref_u_ext[bi] + fr * ref_u_ext[b1] + 16) >> 5);
                int pv_val = (fr == 0) ? ref_v_ext[bi] : (((32 - fr) * ref_v_ext[bi] + fr * ref_v_ext[b1] + 16) >> 5);
                orig_u_mem[(py>>1) + y][(px>>1) + x] = pu_val[W-1:0];
                orig_v_mem[(py>>1) + y][(px>>1) + x] = pv_val[W-1:0];
            end
        end
    endtask

    task automatic drive_rmd(
        input int sz_log2,
        input int px,
        input int py,
        input int ref_raw[0:128],
        input int ref_u_raw[0:64],
        input int ref_v_raw[0:64]
    );
        int N = 1 << sz_log2;
        int to = 0;
        @(negedge clk);
        pu_x         = px[5:0];
        pu_y         = py[5:0];
        pu_size_log2 = sz_log2[2:0];
        start        = 1'b1;
        @(negedge clk);
        start        = 1'b0;

        for (int i = 0; i <= 4*N; i++) begin
            @(negedge clk);
            ref_valid    = 1'b1;
            ref_idx      = i[7:0];
            ref_last     = (i == 4*N);
            ref_sample   = ref_raw[i][W-1:0];
            ref_sample_u = (i <= 2*N) ? ref_u_raw[i][W-1:0] : (BIAS + 512);
            ref_sample_v = (i <= 2*N) ? ref_v_raw[i][W-1:0] : (BIAS + 512);
        end
        @(negedge clk);
        ref_valid = 1'b0;
        ref_last  = 1'b0;

        while (!rmd_done && to < 20000) begin
            @(posedge clk);
            to++;
        end
        if (!rmd_done) begin
            $display("[FAIL] Timeout waiting for rmd_done!");
            total_errors++;
        end
    endtask

    initial begin
        int r_y[0:128], r_u[0:64], r_v[0:64];

        rst_n            = 1'b0;
        start            = 1'b0;
        ref_valid        = 1'b0;
        ref_last         = 1'b0;
        ref_idx          = 8'd0;
        ref_sample       = (BIAS + 512);
        ref_sample_u     = (BIAS + 512);
        ref_sample_v     = (BIAS + 512);
        pu_x             = 6'd0;
        pu_y             = 6'd0;
        pu_size_log2     = 3'd3;
        mpm_cand0        = 6'd0;
        mpm_cand1        = 6'd1;
        mpm_cand2        = 6'd26;
        lambda_motion_q8 = 18'd0;
        cfg_full_35_en   = 1'b1;

        for (int i = 0; i <= 128; i++) r_y[i] = BIAS + 512;
        for (int i = 0; i <= 64; i++) begin r_u[i] = BIAS + 512; r_v[i] = BIAS + 512; end
        for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) orig_y_mem[y][x] = (BIAS + 512);
        for (int y = 0; y < 32; y++) for (int x = 0; x < 32; x++) begin orig_u_mem[y][x] = (BIAS + 512); orig_v_mem[y][x] = (BIAS + 512); end

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // -----------------------------------------------------------------
        // Test 1: 8x8 Fine Negative-Angle Mode 15 + Angular Chroma DM (dir=15)
        // -----------------------------------------------------------------
        for (int i = 0; i <= 32; i++) begin
            r_y[i] = BIAS + 120 + ((i * 53) % 700);
            r_u[i] = BIAS + 200 + ((i * 41) % 500);
            r_v[i] = BIAS + 800 - ((i * 37) % 500);
        end
        synthesize_ang_block(3, 15, 15, r_y, r_u, r_v, 0, 0);
        drive_rmd(3, 0, 0, r_y, r_u, r_v);
        $display("[Test 1] 8x8 Fine Mode 15: got mode=%0d cost=%0d chroma=(%0d,dir=%0d)",
                 best_mode, best_cost, best_chroma_pred_mode, best_chroma_dir);
        if (best_mode !== 6'd15 || best_cost !== 32'd0 || best_chroma_pred_mode !== 3'd4 || best_chroma_dir !== 6'd15) begin
            $display("  [FAIL] Expected mode=15 cost=0 chroma=(4,dir=15)");
            total_errors++;
        end else begin
            $display("  [PASS]");
        end

        // -----------------------------------------------------------------
        // Test 2: 16x16 Fine Negative-Angle Mode 21 + Non-base Chroma DM
        // -----------------------------------------------------------------
        for (int i = 0; i <= 64; i++) r_y[i] = BIAS + 100 + ((i * 67) % 800);
        for (int i = 0; i <= 32; i++) begin
            r_u[i] = BIAS + 150 + ((i * 59) % 600);
            r_v[i] = BIAS + 750 - ((i * 47) % 550);
        end
        synthesize_ang_block(4, 21, 21, r_y, r_u, r_v, 16, 16);
        drive_rmd(4, 16, 16, r_y, r_u, r_v);
        $display("[Test 2] 16x16 Fine Mode 21: got mode=%0d cost=%0d chroma=(%0d,dir=%0d)",
                 best_mode, best_cost, best_chroma_pred_mode, best_chroma_dir);
        if (best_mode !== 6'd21 || best_cost !== 32'd0 || best_chroma_pred_mode !== 3'd4 || best_chroma_dir !== 6'd21) begin
            $display("  [FAIL] Expected mode=21 cost=0 chroma=(4,dir=21)");
            total_errors++;
        end else begin
            $display("  [PASS]");
        end

        // -----------------------------------------------------------------
        // Test 3: 32x32 Catch #1 Coarse-Winner Re-Eval (Mode 6, non-strong)
        // -----------------------------------------------------------------
        for (int i = 0; i <= 128; i++) r_y[i] = BIAS + 150 + ((i * 97 + ((i & 1) ? 180 : 0)) % 750);
        for (int i = 0; i <= 64; i++) begin
            r_u[i] = BIAS + 180 + ((i * 43) % 550);
            r_v[i] = BIAS + 780 - ((i * 31) % 550);
        end
        synthesize_ang_block(5, 6, 6, r_y, r_u, r_v, 32, 0);
        drive_rmd(5, 32, 0, r_y, r_u, r_v);
        $display("[Test 3] 32x32 Coarse->Full Mode 6: got mode=%0d cost=%0d chroma=(%0d,dir=%0d)",
                 best_mode, best_cost, best_chroma_pred_mode, best_chroma_dir);
        if (best_mode !== 6'd6 || best_cost !== 32'd0 || best_chroma_pred_mode !== 3'd4 || best_chroma_dir !== 6'd6) begin
            $display("  [FAIL] Expected mode=6 cost=0 chroma=(4,dir=6)");
            total_errors++;
        end else begin
            $display("  [PASS]");
        end

        // -----------------------------------------------------------------
        // Test 4: MPM Lagrangian Rate Tie-Break (Flat block: mode 0 == MPM0 vs DC=1)
        // -----------------------------------------------------------------
        for (int i = 0; i <= 32; i++) r_y[i] = BIAS + 400;
        for (int i = 0; i <= 16; i++) begin r_u[i] = BIAS + 400; r_v[i] = BIAS + 400; end
        for (int y = 0; y < 8; y++) for (int x = 0; x < 8; x++) orig_y_mem[y][x] = BIAS + 400;
        for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) begin orig_u_mem[y][x] = BIAS + 400; orig_v_mem[y][x] = BIAS + 400; end
        // All modes produce SATD=0; MPM0=6'd29 must beat Planar(0) & DC(1) with lambda > 0!
        mpm_cand0        = 6'd29;
        mpm_cand1        = 6'd1;
        mpm_cand2        = 6'd0;
        lambda_motion_q8 = 18'd15598;
        drive_rmd(3, 0, 0, r_y, r_u, r_v);
        $display("[Test 4] 8x8 MPM Tie-Break (mpm0=29): got mode=%0d cost=%0d", best_mode, best_cost);
        if (best_mode !== 6'd29 || best_cost !== ((18'd15598 * 32'd2) >> 8)) begin
            $display("  [FAIL] Expected mode=29 cost=%0d", (18'd15598 * 32'd2) >> 8);
            total_errors++;
        end else begin
            $display("  [PASS]");
        end

        // -----------------------------------------------------------------
        // Test 5: 32x32 Strong Intra Smoothing Mode 13 (bilinear ref_flt)
        // -----------------------------------------------------------------
        lambda_motion_q8 = 18'd0;
        mpm_cand0 = 6'd0; mpm_cand1 = 6'd1; mpm_cand2 = 6'd26;
        for (int i = 0; i <= 128; i++) begin
            if (i <= 64) r_y[i] = BIAS + 200 + i * 6;
            else         r_y[i] = BIAS + 200 + (i - 64) * 5;
        end
        // Add tiny perturbation on middle top sample < 32 threshold so filtered!=raw!
        r_y[32] = r_y[32] + 10;
        synthesize_ang_block(5, 13, 13, r_y, r_u, r_v, 0, 32);
        drive_rmd(5, 0, 32, r_y, r_u, r_v);
        $display("[Test 5] 32x32 Strong Smooth Mode 13: got mode=%0d cost=%0d", best_mode, best_cost);
        if (best_mode !== 6'd13 || best_cost !== 32'd0) begin
            $display("  [FAIL] Expected mode=13 cost=0");
            total_errors++;
        end else begin
            $display("  [PASS]");
        end

        $display("==================================================");
        if (total_errors == 0)
            $display("*** ALL 5 TESTS PASSED in tb_intra_rmd_35mode ***");
        else
            $display("*** FAILED: %0d ERRORS ***", total_errors);
        $display("==================================================");
        if (total_errors != 0) $fatal(1, "tb_intra_rmd_35mode failed");
        $finish;
    end

endmodule
