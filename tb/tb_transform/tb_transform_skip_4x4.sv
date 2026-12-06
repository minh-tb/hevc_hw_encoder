//=============================================================================
// tb_transform_skip_4x4.sv
// Self-checking unit testbench for Workstream 3C (G-21 4x4 Transform Skip):
//   1. dct_top 1-cycle 4x4 TS forward (<<< 3) & inverse ((+4) >>> 3) + clip
//   2. is_ts ignored cleanly on 8x8 (tu_size_log2 == 3)
//   3. syntax_coeff transform_skip_flag emission (ctx 183/184) + SDH coexistence
//=============================================================================

`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_transform_skip_4x4;

    logic clk;
    logic rst_n;

    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    // dct_top DUT signals
    logic         fwd_inv_n;
    logic [2:0]   tu_size_log2;
    logic         is_dst7;
    logic         is_ts;
    logic         in_valid;
    logic         in_ready;
    logic [16383:0] in_data;
    logic         out_valid;
    logic         out_ready;
    logic [16383:0] out_data;
    logic [2:0]   out_tu_size_log2;
    logic         out_fwd_inv_n;
    logic         fwd_in_done;

    dct_top u_dct_dut (
        .clk             (clk),
        .rst_n           (rst_n),
        .fwd_inv_n       (fwd_inv_n),
        .tu_size_log2    (tu_size_log2),
        .is_dst7         (is_dst7),
        .is_ts           (is_ts),
        .in_valid        (in_valid),
        .in_ready        (in_ready),
        .in_data         (in_data),
        .out_valid       (out_valid),
        .out_ready       (out_ready),
        .out_data        (out_data),
        .out_tu_size_log2(out_tu_size_log2),
        .out_fwd_inv_n   (out_fwd_inv_n),
        .fwd_in_done     (fwd_in_done)
    );

    // syntax_coeff DUT signals (TS + SDH coexistence check)
    logic        sc_cu_valid;
    logic [1:0]  sc_cu_depth;
    logic        sc_coeff_valid;
    logic        sc_coeff_done;
    logic [1:0]  sc_comp_id;
    logic        sc_is_intra;
    logic        sc_is_merge;
    logic [2:0]  sc_tu_size_log2;
    logic        sc_tu_cbf;
    logic [9:0]  sc_last_sig_pos;
    logic        sc_ts_en;
    logic        sc_tu_ts_flag;
    logic        sc_sdh_en;
    logic        sc_rd_en;
    logic [11:0] sc_rd_addr;
    logic signed [15:0] sc_rd_data;
    logic        sc_bin_valid;
    logic        sc_bin_value;
    logic        sc_bin_is_ep;
    logic [7:0]  sc_bin_ctx_id;

    logic signed [15:0] coeff_ram [0:15];

    always @(posedge clk) begin
        if (sc_rd_en) begin
            sc_rd_data <= coeff_ram[sc_rd_addr[3:0]];
        end
    end

    syntax_coeff #(
        .CTX_ID_W (8),
        .COEFF_W  (16)
    ) u_sc_dut (
        .clk               (clk),
        .rst_n             (rst_n),
        .cu_valid          (sc_cu_valid),
        .cu_depth          (sc_cu_depth),
        .coeff_valid       (sc_coeff_valid),
        .coeff_done        (sc_coeff_done),
        .comp_id           (sc_comp_id),
        .is_intra          (sc_is_intra),
        .is_merge          (sc_is_merge),
        .tu_size_log2      (sc_tu_size_log2),
        .tu_cbf            (sc_tu_cbf),
        .last_sig_pos      (sc_last_sig_pos),
        .scan_mode         (2'd0),
        .tu_cg_mask_en     (1'b0),
        .tu_cg_nonzero_mask(64'd0),
        .real_cbf_en       (1'b1),
        .cu_cbf_cb         (1'b1),
        .cu_cbf_cr         (1'b0),
        .sdh_en            (sc_sdh_en),
        .ts_en             (sc_ts_en),
        .tu_ts_flag        (sc_tu_ts_flag),
        .dqp_en            (1'b0),
        .cu_code_dqp       (1'b0),
        .cu_dqp_val        (7'sd0),
        .coeff_rd_en       (sc_rd_en),
        .coeff_rd_addr     (sc_rd_addr),
        .coeff_rd_data     (sc_rd_data),
        .bin_valid         (sc_bin_valid),
        .bin_rdy           (1'b1),
        .bin_value         (sc_bin_value),
        .bin_is_ep         (sc_bin_is_ep),
        .bin_ctx_id        (sc_bin_ctx_id)
    );

    integer total_errors;
    integer r, c;
    logic signed [15:0] test_mat [0:3][0:3];
    logic signed [15:0] got_v, exp_v;

    function automatic signed [15:0] ref_clip_s16(input integer val);
        begin
            if      (val >  32767) ref_clip_s16 =  16'sd32767;
            else if (val < -32768) ref_clip_s16 = -16'sd32768;
            else                   ref_clip_s16 =  val[15:0];
        end
    endfunction

    task automatic run_ts_pass(input logic dir_fwd);
        integer tmp;
        begin
            in_data = 16384'd0;
            for (r = 0; r < 4; r = r + 1)
                for (c = 0; c < 4; c = c + 1)
                    in_data[(r*32 + c)*16 +: 16] = test_mat[r][c];

            @(negedge clk);
            while (!in_ready) @(negedge clk);
            fwd_inv_n    = dir_fwd;
            tu_size_log2 = 3'd2;
            is_dst7      = 1'b1; // Ensure TS bypass overrides DST7 when is_ts=1
            is_ts        = 1'b1;
            in_valid     = 1'b1;
            out_ready    = 1'b1;
            @(negedge clk);
            in_valid     = 1'b0;

            if (!out_valid) begin
                $display("ERROR [TS dir=%0d] Expected 1-cycle out_valid!", dir_fwd);
                total_errors = total_errors + 1;
            end
            for (r = 0; r < 4; r = r + 1) begin
                for (c = 0; c < 4; c = c + 1) begin
                    got_v = $signed(out_data[(r*32 + c)*16 +: 16]);
                    if (dir_fwd)
                        exp_v = ref_clip_s16($signed(test_mat[r][c]) * 8);
                    else
                        exp_v = ref_clip_s16(($signed(test_mat[r][c]) + 4) >>> 3);
                    if (got_v !== exp_v) begin
                        $display("ERROR [TS dir=%0d (%0d,%0d)] in=%0d got=%0d exp=%0d",
                                 dir_fwd, r, c, test_mat[r][c], got_v, exp_v);
                        total_errors = total_errors + 1;
                    end
                end
            end
            @(posedge clk);
        end
    endtask

    integer seen_ts_bin, seen_ts_ctx, ep_sign_bins, timeout;

    initial begin
        total_errors   = 0;
        rst_n          = 1'b0;
        fwd_inv_n      = 1'b1;
        tu_size_log2   = 3'd2;
        is_dst7        = 1'b0;
        is_ts          = 1'b0;
        in_valid       = 1'b0;
        in_data        = 16384'd0;
        out_ready      = 1'b1;
        sc_cu_valid    = 1'b0;
        sc_cu_depth    = 2'd3;
        sc_coeff_valid = 1'b0;
        sc_comp_id     = 2'd1;
        sc_is_intra    = 1'b1;
        sc_is_merge    = 1'b0;
        sc_tu_size_log2= 3'd2;
        sc_tu_cbf      = 1'b1;
        sc_last_sig_pos= 10'd5;
        sc_ts_en       = 1'b0;
        sc_tu_ts_flag  = 1'b0;
        sc_sdh_en      = 1'b0;
        sc_rd_data     = 16'sd0;
        for (r = 0; r < 16; r = r + 1) coeff_ram[r] = 16'sd0;

        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);

        // ---------------------------------------------------------------------
        // Test 1: Forward TS 4x4 (<<< 3 + clip)
        // ---------------------------------------------------------------------
        test_mat[0][0] =  16'sd0;    test_mat[0][1] =  16'sd127;  test_mat[0][2] = -16'sd512;  test_mat[0][3] =  16'sd1023;
        test_mat[1][0] = -16'sd1023; test_mat[1][1] =  16'sd4095; test_mat[1][2] =  16'sd4096; test_mat[1][3] = -16'sd4096;
        test_mat[2][0] = -16'sd4097; test_mat[2][1] =  16'sd32767;test_mat[2][2] = -16'sd32768;test_mat[2][3] = -16'sd1;
        test_mat[3][0] =  16'sd1;    test_mat[3][1] = -16'sd7;    test_mat[3][2] =  16'sd19;   test_mat[3][3] = -16'sd31;
        run_ts_pass(1'b1);
        $display("PASS  [T1] 4x4 Forward Transform Skip (<<< 3 + S16 clip)");

        // ---------------------------------------------------------------------
        // Test 2: Inverse TS 4x4 ((in + 4) >>> 3 without 16b wrap at +32767)
        // ---------------------------------------------------------------------
        test_mat[0][0] =  16'sd0;     test_mat[0][1] =  16'sd32767; test_mat[0][2] = -16'sd32768; test_mat[0][3] = -16'sd5;
        test_mat[1][0] = -16'sd4;     test_mat[1][1] =  16'sd3;     test_mat[1][2] =  16'sd4;      test_mat[1][3] = -16'sd1;
        test_mat[2][0] =  16'sd1016;  test_mat[2][1] = -16'sd8184;  test_mat[2][2] =  16'sd8184;   test_mat[2][3] =  16'sd7;
        test_mat[3][0] = -16'sd9;     test_mat[3][1] =  16'sd12;    test_mat[3][2] = -16'sd12;    test_mat[3][3] =  16'sd255;
        run_ts_pass(1'b0);
        $display("PASS  [T2] 4x4 Inverse Transform Skip ((in + 4) >>> 3, +32767 safe)");

        // ---------------------------------------------------------------------
        // Test 3: Verify is_ts=1 is ignored when tu_size_log2 == 3'd3 (8x8)
        // ---------------------------------------------------------------------
        @(negedge clk);
        while (!in_ready) @(negedge clk);
        fwd_inv_n    = 1'b1;
        tu_size_log2 = 3'd3;
        is_ts        = 1'b1;
        in_valid     = 1'b1;
        @(negedge clk);
        in_valid     = 1'b0;
        if (out_valid) begin
            $display("ERROR [T3] 8x8 wrongly took 1-cycle TS bypass!");
            total_errors = total_errors + 1;
        end
        timeout = 0;
        while (!out_valid && timeout < 100) begin @(posedge clk); timeout = timeout + 1; end
        if (!out_valid) begin
            $display("ERROR [T3] 8x8 DCT timeout");
            total_errors = total_errors + 1;
        end else begin
            $display("PASS  [T3] is_ts=1 cleanly ignored for 8x8 (tu_size_log2=3)");
        end
        @(posedge clk);

        // ---------------------------------------------------------------------
        // Test 4: syntax_coeff Chroma 4x4 TS=1 + SDH coexistence (Catch #2)
        // Coeffs at pos 1 (+2) and pos 5 (-1) => 2 non-zero coeffs, diff=4 >= 4!
        // With SDH=1 even under TS=1: only 1 EP sign bin (for pos 5) is coded!
        // ---------------------------------------------------------------------
        coeff_ram[1] =  16'sd2;
        coeff_ram[5] = -16'sd1;
        @(negedge clk);
        sc_cu_valid = 1'b1;
        sc_cu_depth = 2'd3;
        @(negedge clk);
        sc_cu_valid = 1'b0;

        // Run Luma Y (comp=0, 8x8, cbf=0) first so is_intra_r & cu_depth_r are established
        @(negedge clk);
        sc_comp_id      = 2'd0;
        sc_is_intra     = 1'b1;
        sc_is_merge     = 1'b0;
        sc_tu_size_log2 = 3'd3;
        sc_tu_cbf       = 1'b0;
        sc_last_sig_pos = 10'd0;
        sc_ts_en        = 1'b1;
        sc_tu_ts_flag   = 1'b0;
        sc_sdh_en       = 1'b1;
        sc_coeff_valid  = 1'b1;
        @(negedge clk);
        sc_coeff_valid  = 1'b0;
        timeout = 0;
        while (!sc_coeff_done && timeout < 100) begin @(posedge clk); timeout = timeout + 1; end

        // Now run Chroma Cb (comp=1, 4x4, cbf=1, ts=1, sdh=1)
        @(negedge clk);
        sc_comp_id      = 2'd1; // Cb 4x4 (ctx 184)
        sc_is_intra     = 1'b1;
        sc_is_merge     = 1'b0;
        sc_tu_size_log2 = 3'd2;
        sc_tu_cbf       = 1'b1;
        sc_last_sig_pos = 10'd5;
        sc_ts_en        = 1'b1;
        sc_tu_ts_flag   = 1'b1;
        sc_sdh_en       = 1'b1;
        sc_coeff_valid  = 1'b1;
        @(negedge clk);
        sc_coeff_valid  = 1'b0;

        seen_ts_bin  = -1;
        seen_ts_ctx  = -1;
        ep_sign_bins = 0;
        timeout      = 0;
        while (!sc_coeff_done && timeout < 500) begin
            @(posedge clk);
            if (sc_bin_valid) begin
                if (sc_bin_ctx_id == 8'd184 && !sc_bin_is_ep) begin
                    seen_ts_bin = sc_bin_value;
                    seen_ts_ctx = sc_bin_ctx_id;
                end
                // Note: last_sig_x/y suffixes are 0 here (pos 5 => x=2,y=1 => pfx <= 3 => 0 EP suffix bins)
                // Only EP bins emitted for pos 5 (-1) and pos 1 (+2) are SIGN bins!
                // With SDH=1, pos 1's sign is hidden => ep_sign_bins MUST be 1 (not 2)!
                if (sc_bin_is_ep) begin
                    ep_sign_bins = ep_sign_bins + 1;
                end
            end
            timeout = timeout + 1;
        end
        if (seen_ts_ctx != 8'd184 || seen_ts_bin != 1 || ep_sign_bins != 1) begin
            $display("ERROR [T4] syntax_coeff TS+SDH mismatch: ctx=%0d ts_bin=%0d ep_bins=%0d (exp ctx=184,ts=1,ep=1)",
                     seen_ts_ctx, seen_ts_bin, ep_sign_bins);
            total_errors = total_errors + 1;
        end else begin
            $display("PASS  [T4] syntax_coeff emitted ts_flag=1 on ctx=184 and kept SDH active (1 EP sign bin for 2 coeffs)");
        end

        if (total_errors == 0) begin
            $display("=================================================================");
            $display("ALL TRANSFORM SKIP 4x4 UNIT TESTS PASSED (0 ERRORS)");
            $display("=================================================================");
        end else begin
            $display("FAILED: %0d ERRORS", total_errors);
            $fatal(1, "tb_transform_skip_4x4 failed");
        end
        $finish;
    end

endmodule
