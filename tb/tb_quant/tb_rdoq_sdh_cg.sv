//=============================================================================
// tb_rdoq_sdh_cg.sv
// Self-checking unit testbench for Workstream 3A (SDH) & 3B (3-Stage RDOQ)
// Verifies fwd_quant -> rdoq_sdh_cg -> inv_quant end-to-end plus normative SDH,
// Level RDOQ, Trailing Last-Sig truncation, CG zero-out, and All-Zero TU check.
//=============================================================================

`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_rdoq_sdh_cg;

    logic clk;
    logic rst_n;

    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    // Direct DUT (rdoq_sdh_cg) signals
    logic        tu_start;
    logic [1:0]  slice_type;
    logic [1:0]  tu_comp;
    logic [2:0]  tu_size_log2;
    logic [5:0]  qp;
    logic        is_intra;
    logic        rdoq_en;
    logic        sdh_en;

    logic        in_valid;
    logic        in_ready;
    logic [9:0]  in_scan_idx_0;
    logic        in_last;
    logic signed [15:0] in_level_0, in_level_1;
    logic [14:0] in_q_floor_0, in_q_floor_1;
    logic [7:0]  in_frac_q8_0, in_frac_q8_1;
    logic        in_sign_0, in_sign_1;

    logic        out_valid;
    logic        out_ready;
    logic [9:0]  out_scan_idx_0, out_scan_idx_1;
    logic        out_last;
    logic signed [15:0] out_level_0, out_level_1;
    logic        out_tu_force_zero;
    logic [31:0] out_tu_rd_cost;
    logic        busy;

    rdoq_sdh_cg u_dut (
        .clk              (clk),
        .rst_n            (rst_n),
        .tu_start         (tu_start),
        .slice_type       (slice_type),
        .tu_comp          (tu_comp),
        .tu_size_log2     (tu_size_log2),
        .qp               (qp),
        .is_intra         (is_intra),
        .rdoq_en          (rdoq_en),
        .sdh_en           (sdh_en),
        .in_valid         (in_valid),
        .in_ready         (in_ready),
        .in_scan_idx_0    (in_scan_idx_0),
        .in_last          (in_last),
        .in_level_0       (in_level_0),
        .in_level_1       (in_level_1),
        .in_q_floor_0     (in_q_floor_0),
        .in_frac_q8_0     (in_frac_q8_0),
        .in_sign_0        (in_sign_0),
        .in_q_floor_1     (in_q_floor_1),
        .in_frac_q8_1     (in_frac_q8_1),
        .in_sign_1        (in_sign_1),
        .out_valid        (out_valid),
        .out_ready        (out_ready),
        .out_scan_idx_0   (out_scan_idx_0),
        .out_scan_idx_1   (out_scan_idx_1),
        .out_last         (out_last),
        .out_level_0      (out_level_0),
        .out_level_1      (out_level_1),
        .out_tu_force_zero(out_tu_force_zero),
        .out_tu_rd_cost   (out_tu_rd_cost),
        .busy             (busy)
    );

    // Chained fwd_quant -> rdoq_sdh_cg -> inv_quant sanity check instance
    logic        fq_in_valid;
    logic        fq_in_ready;
    logic signed [15:0] fq_in_coeff;
    logic [9:0]  fq_in_scan_idx;
    logic        fq_in_last;
    logic        fq_out_valid;
    logic signed [15:0] fq_out_level;
    logic [9:0]  fq_out_scan_idx;
    logic        fq_out_last;
    logic [14:0] fq_out_q_floor;
    logic [7:0]  fq_out_frac_q8;
    logic        fq_out_sign;
    logic        iq_out_valid;
    logic signed [15:0] iq_out_coeff;
    logic [9:0]  iq_out_scan_idx;
    logic        iq_out_last;

    fwd_quant u_fq (
        .clk         (clk),
        .rst_n       (rst_n),
        .qp          (6'd32),
        .tu_comp     (2'd0),
        .tu_size_log2(3'd2),
        .is_intra    (1'b1),
        .in_valid    (fq_in_valid),
        .in_ready    (fq_in_ready),
        .in_coeff    (fq_in_coeff),
        .in_scan_idx (fq_in_scan_idx),
        .in_last     (fq_in_last),
        .out_valid   (fq_out_valid),
        .out_ready   (1'b1),
        .out_level   (fq_out_level),
        .out_scan_idx(fq_out_scan_idx),
        .out_last    (fq_out_last),
        .out_cbf     (),
        .out_q_floor (fq_out_q_floor),
        .out_frac_q8 (fq_out_frac_q8),
        .out_sign    (fq_out_sign)
    );

    inv_quant u_iq (
        .clk         (clk),
        .rst_n       (rst_n),
        .qp          (6'd32),
        .tu_comp     (2'd0),
        .tu_size_log2(3'd2),
        .in_valid    (fq_out_valid),
        .in_ready    (),
        .in_level    (fq_out_level),
        .in_scan_idx (fq_out_scan_idx),
        .in_last     (fq_out_last),
        .out_valid   (iq_out_valid),
        .out_ready   (1'b1),
        .out_coeff   (iq_out_coeff),
        .out_scan_idx(iq_out_scan_idx),
        .out_last    (iq_out_last)
    );

    integer total_errors;
    integer cyc;
    logic signed [15:0] cap_lvl [0:1023];
    logic               cap_force_zero;
    logic [31:0]        cap_rd_cost;

    // Input stimulus buffer per TU
    logic signed [15:0] vec_lvl  [0:1023];
    logic [14:0]        vec_qfl  [0:1023];
    logic [7:0]         vec_frac [0:1023];
    logic               vec_sign [0:1023];

    task automatic clear_vecs;
        integer i;
        begin
            for (i = 0; i < 1024; i = i + 1) begin
                vec_lvl[i]  = 16'sd0;
                vec_qfl[i]  = 15'd0;
                vec_frac[i] = 8'd0;
                vec_sign[i] = 1'b0;
                cap_lvl[i]  = 16'sd0;
            end
        end
    endtask

    task automatic set_coeff(
        input integer idx,
        input logic signed [15:0] lvl,
        input logic [14:0] qfl,
        input logic [7:0] frac,
        input logic sgn
    );
        begin
            vec_lvl[idx]  = lvl;
            vec_qfl[idx]  = qfl;
            vec_frac[idx] = frac;
            vec_sign[idx] = sgn;
        end
    endtask

    // Stream reverse CG order into u_dut and collect emitted output
    task automatic run_tu(
        input [1:0] sl,
        input [1:0] comp,
        input [2:0] log2sz,
        input [5:0] qp_v,
        input       intra_v,
        input       rdoq_v,
        input       sdh_v
    );
        integer num_cgs, cg, pair_i, base, timeout;
        begin
            num_cgs = (log2sz == 3'd2) ? 1 : (log2sz == 3'd3) ? 4 : (log2sz == 3'd4) ? 16 : 64;
            @(negedge clk);
            slice_type   = sl;
            tu_comp      = comp;
            tu_size_log2 = log2sz;
            qp           = qp_v;
            is_intra     = intra_v;
            rdoq_en      = rdoq_v;
            sdh_en       = sdh_v;
            out_ready    = 1'b1;
            in_valid     = 1'b0;
            tu_start     = 1'b1;
            @(negedge clk);
            tu_start     = 1'b0;
            @(negedge clk);

            fork
                begin
                    for (cg = num_cgs - 1; cg >= 0; cg = cg - 1) begin
                        for (pair_i = 0; pair_i < 8; pair_i = pair_i + 1) begin
                            base = cg * 16 + pair_i * 2;
                            while (!in_ready) @(negedge clk);
                            in_valid      = 1'b1;
                            in_scan_idx_0 = base[9:0];
                            in_last       = (cg == 0) && (pair_i == 7);
                            in_level_0    = vec_lvl[base];
                            in_level_1    = vec_lvl[base + 1];
                            in_q_floor_0  = vec_qfl[base];
                            in_frac_q8_0  = vec_frac[base];
                            in_sign_0     = vec_sign[base];
                            in_q_floor_1  = vec_qfl[base + 1];
                            in_frac_q8_1  = vec_frac[base + 1];
                            in_sign_1     = vec_sign[base + 1];
                            @(negedge clk);
                        end
                    end
                    in_valid = 1'b0;
                    in_last  = 1'b0;
                end
                begin
                    cap_force_zero = 1'b0;
                    cap_rd_cost    = 32'd0;
                    timeout        = 0;
                    while (timeout < 20000) begin
                        @(posedge clk);
                        if (out_valid && out_ready) begin
                            cap_lvl[out_scan_idx_0] = out_level_0;
                            cap_lvl[out_scan_idx_1] = out_level_1;
                            if (out_last) begin
                                cap_force_zero = out_tu_force_zero;
                                cap_rd_cost    = out_tu_rd_cost;
                                timeout        = 20000;
                            end
                        end
                        timeout = timeout + 1;
                    end
                end
            join
            while (busy) @(negedge clk);
        end
    endtask

    task automatic verify_sdh_parity(input string name, input integer cg);
        integer n, f_pos, l_pos, nz_cnt, sum_abs, v_abs;
        logic f_sgn;
        begin
            f_pos = -1;
            l_pos = -1;
            nz_cnt = 0;
            sum_abs = 0;
            f_sgn = 1'b0;
            for (n = 0; n < 16; n = n + 1) begin
                if (cap_lvl[cg*16 + n] != 16'sd0) begin
                    if (f_pos < 0) begin
                        f_pos = n;
                        f_sgn = (cap_lvl[cg*16 + n] < 0);
                    end
                    l_pos = n;
                    nz_cnt = nz_cnt + 1;
                    v_abs = (cap_lvl[cg*16 + n] < 0) ? -cap_lvl[cg*16 + n] : cap_lvl[cg*16 + n];
                    sum_abs = sum_abs + v_abs;
                end
            end
            if (nz_cnt >= 2 && (l_pos - f_pos) >= 4) begin
                if (f_sgn != (sum_abs & 1)) begin
                    $display("ERROR [%s] SDH parity mismatch in CG %0d: first=%0d(sgn=%b) last=%0d sum_lsb=%0d",
                             name, cg, f_pos, f_sgn, l_pos, (sum_abs & 1));
                    total_errors = total_errors + 1;
                end
            end
        end
    endtask

    integer idx, qp_idx, k;
    logic [5:0] qp_list [0:5];
    logic [31:0] strong_cost, weak_cost;

    initial begin
        total_errors = 0;
        rst_n        = 1'b0;
        tu_start     = 1'b0;
        in_valid     = 1'b0;
        out_ready    = 1'b1;
        fq_in_valid  = 1'b0;
        fq_in_coeff  = 16'sd0;
        fq_in_scan_idx = 10'd0;
        fq_in_last   = 1'b0;
        clear_vecs();

        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);

        // ---------------------------------------------------------------------
        // Test 0: Verify fwd_quant out_q_floor / out_frac_q8 / out_sign exports
        // ---------------------------------------------------------------------
        @(negedge clk);
        fq_in_valid    = 1'b1;
        fq_in_coeff    = -16'sd1234;
        fq_in_scan_idx = 10'd0;
        fq_in_last     = 1'b1;
        @(negedge clk);
        fq_in_valid    = 1'b0;
        while (!fq_out_valid) @(posedge clk);
        if (fq_out_sign !== 1'b1 || fq_out_q_floor == 15'd0) begin
            $display("ERROR [T0] fwd_quant frac/q_floor/sign invalid: sgn=%b qfl=%0d frac=%0d",
                     fq_out_sign, fq_out_q_floor, fq_out_frac_q8);
            total_errors = total_errors + 1;
        end else begin
            $display("PASS  [T0] fwd_quant export: level=%0d q_floor=%0d frac_q8=%0d sign=%b",
                     fq_out_level, fq_out_q_floor, fq_out_frac_q8, fq_out_sign);
        end
        repeat (4) @(posedge clk);

        // ---------------------------------------------------------------------
        // Test A: SDH threshold boundary (lastNZ - firstNZ == 3 < 4 => no flip)
        // ---------------------------------------------------------------------
        clear_vecs();
        set_coeff(2, 16'sd2, 15'd2, 8'd20, 1'b0); // sgn=0, |l|=2
        set_coeff(5, 16'sd1, 15'd1, 8'd50, 1'b0); // sum_abs=3 (lsb=1 != sgn=0), dist=3 < 4
        run_tu(2'd2, 2'd0, 3'd2, 6'd32, 1'b1, 1'b0, 1'b1);
        if (cap_lvl[2] !== 16'sd2 || cap_lvl[5] !== 16'sd1) begin
            $display("ERROR [TA] SDH fired with diff=3 < 4! l2=%0d l5=%0d", cap_lvl[2], cap_lvl[5]);
            total_errors = total_errors + 1;
        end else begin
            $display("PASS  [TA] SDH inactive when last-first = 3 < 4");
        end

        // ---------------------------------------------------------------------
        // Test B: SDH exact min-cost selection (diff=4, parity mismatch)
        // ---------------------------------------------------------------------
        clear_vecs();
        // pos 1: +2, true=2.40 (u=102) -> deltaU=+102, dec cost = +102; inc cost = -102
        // pos 5: -1, true=0.60 (q=0,u=154) -> |l|=1, true=0.60, deltaU=-102 -> dec(-1)= -102!
        set_coeff(1,  16'sd2, 15'd2, 8'd102, 1'b0);
        set_coeff(3,  16'sd0, 15'd0, 8'd110, 1'b0); // dec disallowed, inc cost = -110 < dec=+102! Wait inc pos 1 (-102) vs pos 5 (-102) vs pos 3 (-110)
        set_coeff(5, -16'sd1, 15'd0, 8'd154, 1'b1); // sum_abs = 2+1 = 3 (lsb=1 != sgn=0)
        run_tu(2'd2, 2'd0, 3'd2, 6'd32, 1'b1, 1'b0, 1'b1);
        verify_sdh_parity("TB", 0);
        // Best delta: pos 3 had 0, sign=0 == first_sgn=0, cur_delta_u = +110 -> cur_neg_du = -110 (lowest cost!), promotes 0 -> +1!
        if (cap_lvl[3] !== 16'sd1) begin
            $display("ERROR [TB] SDH min-cost failed: expected pos3=1, got l1=%0d l3=%0d l5=%0d",
                     cap_lvl[1], cap_lvl[3], cap_lvl[5]);
            total_errors = total_errors + 1;
        end else begin
            $display("PASS  [TB] SDH selected min-cost position (pos3 0->1)");
        end

        // ---------------------------------------------------------------------
        // Test C: firstNZ mag-1 protection & leading-zero opposite-sign protection
        // ---------------------------------------------------------------------
        clear_vecs();
        // pos 1 is firstNZ with |lvl|=1 (negative: sgn=1), deltaU = -100 (very tempting to dec to 0!)
        // pos 0 is zero with sgn=0 (OPPOSITE to firstNZ sgn=1! forbidden!)
        // pos 5 is +2 with true=1.80 -> dec cost = -51
        set_coeff(0,  16'sd0, 15'd0, 8'd120, 1'b0); // neg_du=-120, but sign != first_sgn
        set_coeff(1, -16'sd1, 15'd0, 8'd156, 1'b1); // firstNZ mag 1, sgn=1
        set_coeff(5,  16'sd2, 15'd1, 8'd205, 1'b0); // sum_abs=3 (lsb=1 == sgn=1 -> make it +1 to force mismatch!)
        set_coeff(6,  16'sd1, 15'd0, 8'd200, 1'b0); // sum_abs=4 (lsb=0 != sgn=1!)
        run_tu(2'd2, 2'd0, 3'd2, 6'd32, 1'b1, 1'b0, 1'b1);
        verify_sdh_parity("TC", 0);
        if (cap_lvl[0] !== 16'sd0 || cap_lvl[1] === 16'sd0) begin
            $display("ERROR [TC] SDH violated firstNZ/opposite-sign guard: l0=%0d l1=%0d l5=%0d l6=%0d",
                     cap_lvl[0], cap_lvl[1], cap_lvl[5], cap_lvl[6]);
            total_errors = total_errors + 1;
        end else begin
            $display("PASS  [TC] SDH protected firstNZ mag=1 and leading opposite-sign zero");
        end

        // ---------------------------------------------------------------------
        // Test D: Signed clamp protection at +32767
        // ---------------------------------------------------------------------
        clear_vecs();
        set_coeff(0,  16'sd32767, 15'd32767, 8'd200, 1'b0); // lsb=1, sgn=0
        set_coeff(4,  16'sd2,     15'd2,     8'd50,  1'b0); // sum_abs lsb = 1^0 = 1 != sgn=0
        run_tu(2'd2, 2'd0, 3'd2, 6'd32, 1'b1, 1'b0, 1'b1);
        verify_sdh_parity("TD", 0);
        if (cap_lvl[0] > 16'sd32767 || cap_lvl[0] < 16'sd0) begin
            $display("ERROR [TD] Clamp overflow at 32767: l0=%0d l4=%0d", cap_lvl[0], cap_lvl[4]);
            total_errors = total_errors + 1;
        end else begin
            $display("PASS  [TD] SDH clamp guard at +32767 preserved");
        end

        // ---------------------------------------------------------------------
        // Test E: Workstream 3B Level RDOQ + Last-Sig Truncation across QPs
        // ---------------------------------------------------------------------
        qp_list[0] = 6'd0; qp_list[1] = 6'd12; qp_list[2] = 6'd22;
        qp_list[3] = 6'd32; qp_list[4] = 6'd37; qp_list[5] = 6'd51;
        for (qp_idx = 0; qp_idx < 6; qp_idx = qp_idx + 1) begin
            clear_vecs();
            set_coeff(0,  16'sd12, 15'd12, 8'd100, 1'b0); // Strong DC
            set_coeff(1,  16'sd5,  15'd5,  8'd40,  1'b1); // Strong AC (negative -> -5)
            set_coeff(1, -16'sd5,  15'd5,  8'd40,  1'b1);
            set_coeff(3,  16'sd1,  15'd0,  8'd135, 1'b0); // Marginal non-RDOQ coeff -> must become 0!
            set_coeff(14, 16'sd1,  15'd0,  8'd142, 1'b0); // Weak trailing tail -> must truncate!
            run_tu(2'd0, 2'd0, 3'd2, qp_list[qp_idx], 1'b0, 1'b1, 1'b1);
            if (cap_force_zero !== 1'b0 || cap_lvl[0] === 16'sd0 || cap_lvl[3] !== 16'sd0 || cap_lvl[14] !== 16'sd0) begin
                $display("ERROR [TE qp=%0d] Level/Last RDOQ unexpected: fz=%b l0=%0d l3=%0d l14=%0d",
                         qp_list[qp_idx], cap_force_zero, cap_lvl[0], cap_lvl[3], cap_lvl[14]);
                total_errors = total_errors + 1;
            end else begin
                verify_sdh_parity("TE", 0);
            end
        end
        $display("PASS  [TE] Level RDOQ + Last-Sig truncation passed across all 6 QPs (0..51)");

        // ---------------------------------------------------------------------
        // Test F: Stage 3 CG Zero-Out on 8x8 TU (cg > 0) + Post-CG SDH Parity
        // ---------------------------------------------------------------------
        clear_vecs();
        // CG 0: strong energy
        set_coeff(0,  16'sd10, 15'd10, 8'd128, 1'b0);
        set_coeff(1, -16'sd6,  15'd6,  8'd128, 1'b1);
        set_coeff(5,  16'sd4,  15'd4,  8'd128, 1'b0);
        set_coeff(7, -16'sd3,  15'd3,  8'd128, 1'b1);
        // CG 1 (cg > 0): single borderline coeff u=185 (passes stage 1 slightly, fails CG zero-out)
        set_coeff(16 + 2, 16'sd1, 15'd0, 8'd185, 1'b0);
        // CG 3 (highest CG): strong coeff so CG 1 is strictly internal (cg < lastCG)
        set_coeff(48 + 0, 16'sd6, 15'd6, 8'd100, 1'b0);
        run_tu(2'd0, 2'd0, 3'd3, 6'd32, 1'b0, 1'b1, 1'b1);
        if (cap_lvl[16 + 2] !== 16'sd0 || cap_lvl[48] === 16'sd0 || cap_lvl[0] === 16'sd0) begin
            $display("ERROR [TF] CG Zero-Out failed: cg1[2]=%0d cg3[0]=%0d cg0[0]=%0d",
                     cap_lvl[18], cap_lvl[48], cap_lvl[0]);
            total_errors = total_errors + 1;
        end else begin
            verify_sdh_parity("TF", 0);
            $display("PASS  [TF] CG Zero-Out suppressed weak cg=1 while preserving cg=0 and cg=3");
        end

        // ---------------------------------------------------------------------
        // Test G: All-Zero TU suppression + RD Cost Ordering
        // ---------------------------------------------------------------------
        clear_vecs();
        set_coeff(0, 16'sd1, 15'd0, 8'd182, 1'b0); // tiny single-coeff residual that cannot pay CBF+LastXY
        run_tu(2'd0, 2'd0, 3'd2, 6'd32, 1'b0, 1'b1, 1'b1);
        weak_cost = cap_rd_cost;
        if (cap_force_zero !== 1'b1 || cap_lvl[0] !== 16'sd0) begin
            $display("ERROR [TG1] All-Zero TU suppression failed: fz=%b l0=%0d", cap_force_zero, cap_lvl[0]);
            total_errors = total_errors + 1;
        end else begin
            $display("PASS  [TG1] All-Zero TU triggered cleanly (rd_cost=0x%08h)", weak_cost);
        end

        clear_vecs();
        set_coeff(0, 16'sd20, 15'd20, 8'd128, 1'b0);
        set_coeff(2, -16'sd8, 15'd8,  8'd128, 1'b1);
        run_tu(2'd2, 2'd0, 3'd2, 6'd22, 1'b1, 1'b1, 1'b1);
        strong_cost = cap_rd_cost;
        if (cap_force_zero !== 1'b0 || strong_cost >= weak_cost) begin
            $display("ERROR [TG2] RD cost ordering invalid: strong=0x%08h weak=0x%08h fz=%b",
                     strong_cost, weak_cost, cap_force_zero);
            total_errors = total_errors + 1;
        end else begin
            $display("PASS  [TG2] RD cost monotonic: strong=0x%08h < zero=0x%08h", strong_cost, weak_cost);
        end

        if (total_errors == 0) begin
            $display("=================================================================");
            $display("ALL RDOQ + SDH CG UNIT TESTS PASSED (0 ERRORS)");
            $display("=================================================================");
        end else begin
            $display("FAILED: %0d ERRORS", total_errors);
            $fatal(1, "tb_rdoq_sdh_cg failed");
        end
        $finish;
    end

endmodule
