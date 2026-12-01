//=============================================================================
// tb_sao_stats.sv
// Comprehensive Verification Testbench for sao_stats Multi-Mode RDO Decision
// Tests:
//   - 2D 1-cycle-latency SRAM pipeline alignment (d1 -> d2)
//   - Non-last CTU border skip (Y: x>=60||y>=60, C: x>=28||y>=30) & {OFF, BO} causality
//   - Safeguard #1 offset clamp [-15, +15] & cyclic BO 32-band sweep
//   - Independent Y vs joint Cb+Cr decision (syntax_sao conformance)
//   - Last CTU (1,1) all 4 EO classes (0, 1, 2, 3) RDO & sign constraints
//   - ctu_qp lambda scaling sensitivity (low QP accepts tiny gain, high QP picks OFF)
//=============================================================================

`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_sao_stats;

    logic        clk;
    logic        rst_n;
    logic        start;
    logic        done;

    logic [5:0]  ctu_x;
    logic [5:0]  ctu_y;
    logic [11:0] frame_width_px;
    logic [11:0] frame_height_px;
    logic [5:0]  ctu_qp;

    logic        rec_rd_valid;
    logic [5:0]  rec_rd_x;
    logic [5:0]  rec_rd_y;
    logic [1:0]  rec_rd_comp;
    logic [9:0]  rec_resp_data;

    logic        org_rd_valid;
    logic [5:0]  org_rd_x;
    logic [5:0]  org_rd_y;
    logic [1:0]  org_rd_comp;
    logic [9:0]  org_resp_data;

    logic [5:0]  sao_type;
    logic [5:0]  eo_class;
    logic [74:0] eo_offset;
    logic [14:0] band_pos;
    logic [59:0] bo_offset;
    logic        sao_merge_left;
    logic        sao_merge_up;

    logic        left_sao_valid;
    logic [5:0]  left_sao_type;
    logic [5:0]  left_eo_class;
    logic [74:0] left_eo_offset;
    logic [14:0] left_band_pos;
    logic [59:0] left_bo_offset;
    logic        top_sao_valid;
    logic [5:0]  top_sao_type;
    logic [5:0]  top_eo_class;
    logic [74:0] top_eo_offset;
    logic [14:0] top_band_pos;
    logic [59:0] top_bo_offset;

    logic        par_sao_merge_left;
    logic        par_sao_merge_up;

    // Legacy FULL_FRAME_EO_EN=0 instance signals
    logic        leg_done;
    logic        leg_rec_rd_valid, leg_org_rd_valid;
    logic [5:0]  leg_rec_rd_x, leg_rec_rd_y, leg_org_rd_x, leg_org_rd_y;
    logic [1:0]  leg_rec_rd_comp, leg_org_rd_comp;
    logic [9:0]  leg_rec_resp_data, leg_org_resp_data;
    logic [5:0]  leg_sao_type, leg_eo_class;
    logic [74:0] leg_eo_offset;
    logic [14:0] leg_band_pos;
    logic [59:0] leg_bo_offset;
    logic        leg_sao_merge_left, leg_sao_merge_up;

    logic [9:0]  par_rec_resp_y, par_rec_resp_cb, par_rec_resp_cr;
    logic [9:0]  par_org_resp_y, par_org_resp_u,  par_org_resp_v;
    logic        par_rec_rd_valid, par_org_rd_valid;
    logic [5:0]  par_rec_rd_x, par_rec_rd_y, par_org_rd_x, par_org_rd_y;
    logic [1:0]  par_rec_rd_comp, par_org_rd_comp;
    logic        par_done;
    logic [5:0]  par_sao_type, par_eo_class;
    logic [74:0] par_eo_offset;
    logic [14:0] par_band_pos;
    logic [59:0] par_bo_offset;

    sao_stats #(
        .SINGLE_PASS_CAUSAL_SYNC(0),
        .PARALLEL_YCBCR_MODE(0)
    ) dut (
        .clk(clk),
        .rst_n(rst_n),
        .start(start),
        .done(done),
        .ctu_x(ctu_x),
        .ctu_y(ctu_y),
        .frame_width_px(frame_width_px),
        .frame_height_px(frame_height_px),
        .ctu_qp(ctu_qp),
        .rec_rd_valid(rec_rd_valid),
        .rec_rd_x(rec_rd_x),
        .rec_rd_y(rec_rd_y),
        .rec_rd_comp(rec_rd_comp),
        .rec_resp_data(rec_resp_data),
        .org_rd_valid(org_rd_valid),
        .org_rd_x(org_rd_x),
        .org_rd_y(org_rd_y),
        .org_rd_comp(org_rd_comp),
        .org_resp_data(org_resp_data),
        .rec_cb_resp_data(10'd0),
        .rec_cr_resp_data(10'd0),
        .org_u_resp_data(10'd0),
        .org_v_resp_data(10'd0),
        .sao_type(sao_type),
        .eo_class(eo_class),
        .eo_offset(eo_offset),
        .band_pos(band_pos),
        .bo_offset(bo_offset),
        .left_sao_valid(left_sao_valid),
        .left_sao_type(left_sao_type),
        .left_eo_class(left_eo_class),
        .left_eo_offset(left_eo_offset),
        .left_band_pos(left_band_pos),
        .left_bo_offset(left_bo_offset),
        .top_sao_valid(top_sao_valid),
        .top_sao_type(top_sao_type),
        .top_eo_class(top_eo_class),
        .top_eo_offset(top_eo_offset),
        .top_band_pos(top_band_pos),
        .top_bo_offset(top_bo_offset),
        .sao_merge_left(sao_merge_left),
        .sao_merge_up(sao_merge_up)
    );

    sao_stats #(
        .SINGLE_PASS_CAUSAL_SYNC(0),
        .PARALLEL_YCBCR_MODE(1)
    ) dut_par (
        .clk(clk),
        .rst_n(rst_n),
        .start(start),
        .done(par_done),
        .ctu_x(ctu_x),
        .ctu_y(ctu_y),
        .frame_width_px(frame_width_px),
        .frame_height_px(frame_height_px),
        .ctu_qp(ctu_qp),
        .rec_rd_valid(par_rec_rd_valid),
        .rec_rd_x(par_rec_rd_x),
        .rec_rd_y(par_rec_rd_y),
        .rec_rd_comp(par_rec_rd_comp),
        .rec_resp_data(par_rec_resp_y),
        .org_rd_valid(par_org_rd_valid),
        .org_rd_x(par_org_rd_x),
        .org_rd_y(par_org_rd_y),
        .org_rd_comp(par_org_rd_comp),
        .org_resp_data(par_org_resp_y),
        .rec_cb_resp_data(par_rec_resp_cb),
        .rec_cr_resp_data(par_rec_resp_cr),
        .org_u_resp_data(par_org_resp_u),
        .org_v_resp_data(par_org_resp_v),
        .sao_type(par_sao_type),
        .eo_class(par_eo_class),
        .eo_offset(par_eo_offset),
        .band_pos(par_band_pos),
        .bo_offset(par_bo_offset),
        .left_sao_valid(left_sao_valid),
        .left_sao_type(left_sao_type),
        .left_eo_class(left_eo_class),
        .left_eo_offset(left_eo_offset),
        .left_band_pos(left_band_pos),
        .left_bo_offset(left_bo_offset),
        .top_sao_valid(top_sao_valid),
        .top_sao_type(top_sao_type),
        .top_eo_class(top_eo_class),
        .top_eo_offset(top_eo_offset),
        .top_band_pos(top_band_pos),
        .top_bo_offset(top_bo_offset),
        .sao_merge_left(par_sao_merge_left),
        .sao_merge_up(par_sao_merge_up)
    );

    sao_stats #(
        .SINGLE_PASS_CAUSAL_SYNC(0),
        .PARALLEL_YCBCR_MODE(0),
        .FULL_FRAME_EO_EN(0)
    ) dut_legacy (
        .clk(clk),
        .rst_n(rst_n),
        .start(start),
        .done(leg_done),
        .ctu_x(ctu_x),
        .ctu_y(ctu_y),
        .frame_width_px(frame_width_px),
        .frame_height_px(frame_height_px),
        .ctu_qp(ctu_qp),
        .rec_rd_valid(leg_rec_rd_valid),
        .rec_rd_x(leg_rec_rd_x),
        .rec_rd_y(leg_rec_rd_y),
        .rec_rd_comp(leg_rec_rd_comp),
        .rec_resp_data(leg_rec_resp_data),
        .org_rd_valid(leg_org_rd_valid),
        .org_rd_x(leg_org_rd_x),
        .org_rd_y(leg_org_rd_y),
        .org_rd_comp(leg_org_rd_comp),
        .org_resp_data(leg_org_resp_data),
        .rec_cb_resp_data(10'd0),
        .rec_cr_resp_data(10'd0),
        .org_u_resp_data(10'd0),
        .org_v_resp_data(10'd0),
        .sao_type(leg_sao_type),
        .eo_class(leg_eo_class),
        .eo_offset(leg_eo_offset),
        .band_pos(leg_band_pos),
        .bo_offset(leg_bo_offset),
        .left_sao_valid(left_sao_valid),
        .left_sao_type(left_sao_type),
        .left_eo_class(left_eo_class),
        .left_eo_offset(left_eo_offset),
        .left_band_pos(left_band_pos),
        .left_bo_offset(left_bo_offset),
        .top_sao_valid(top_sao_valid),
        .top_sao_type(top_sao_type),
        .top_eo_class(top_eo_class),
        .top_eo_offset(top_eo_offset),
        .top_band_pos(top_band_pos),
        .top_bo_offset(top_bo_offset),
        .sao_merge_left(leg_sao_merge_left),
        .sao_merge_up(leg_sao_merge_up)
    );

    initial begin
        clk = 0;
        forever #5 clk = ~clk;
    end

    // True 2D 1-cycle latency SRAM arrays
    logic [9:0] mem_rec_y  [0:63][0:63], mem_org_y  [0:63][0:63];
    logic [9:0] mem_rec_cb [0:31][0:31], mem_org_cb [0:31][0:31];
    logic [9:0] mem_rec_cr [0:31][0:31], mem_org_cr [0:31][0:31];

    always @(posedge clk) begin
        if (rec_rd_valid) begin
            if      (rec_rd_comp == 2'd0) rec_resp_data <= mem_rec_y [rec_rd_y][rec_rd_x];
            else if (rec_rd_comp == 2'd1) rec_resp_data <= mem_rec_cb[rec_rd_y[4:0]][rec_rd_x[4:0]];
            else                          rec_resp_data <= mem_rec_cr[rec_rd_y[4:0]][rec_rd_x[4:0]];
        end
        if (org_rd_valid) begin
            if      (org_rd_comp == 2'd0) org_resp_data <= mem_org_y [org_rd_y][org_rd_x];
            else if (org_rd_comp == 2'd1) org_resp_data <= mem_org_cb[org_rd_y[4:0]][org_rd_x[4:0]];
            else                          org_resp_data <= mem_org_cr[org_rd_y[4:0]][org_rd_x[4:0]];
        end
        if (par_rec_rd_valid) begin
            par_rec_resp_y  <= mem_rec_y [par_rec_rd_y][par_rec_rd_x];
            par_rec_resp_cb <= mem_rec_cb[par_rec_rd_y[4:0]][par_rec_rd_x[4:0]];
            par_rec_resp_cr <= mem_rec_cr[par_rec_rd_y[4:0]][par_rec_rd_x[4:0]];
        end
        if (par_org_rd_valid) begin
            par_org_resp_y <= mem_org_y [par_org_rd_y][par_org_rd_x];
            par_org_resp_u <= mem_org_cb[par_org_rd_y[4:0]][par_org_rd_x[4:0]];
            par_org_resp_v <= mem_org_cr[par_org_rd_y[4:0]][par_org_rd_x[4:0]];
        end
        if (leg_rec_rd_valid) begin
            if      (leg_rec_rd_comp == 2'd0) leg_rec_resp_data <= mem_rec_y [leg_rec_rd_y][leg_rec_rd_x];
            else if (leg_rec_rd_comp == 2'd1) leg_rec_resp_data <= mem_rec_cb[leg_rec_rd_y[4:0]][leg_rec_rd_x[4:0]];
            else                              leg_rec_resp_data <= mem_rec_cr[leg_rec_rd_y[4:0]][leg_rec_rd_x[4:0]];
        end
        if (leg_org_rd_valid) begin
            if      (leg_org_rd_comp == 2'd0) leg_org_resp_data <= mem_org_y [leg_org_rd_y][leg_org_rd_x];
            else if (leg_org_rd_comp == 2'd1) leg_org_resp_data <= mem_org_cb[leg_org_rd_y[4:0]][leg_org_rd_x[4:0]];
            else                              leg_org_resp_data <= mem_org_cr[leg_org_rd_y[4:0]][leg_org_rd_x[4:0]];
        end
    end

    int total_errors = 0;

    task automatic fill_flat(input logic [9:0] v_rec, input logic [9:0] v_org);
        for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) begin
            mem_rec_y[y][x] = v_rec;
            mem_org_y[y][x] = v_org;
        end
        for (int y = 0; y < 32; y++) for (int x = 0; x < 32; x++) begin
            mem_rec_cb[y][x] = v_rec; mem_org_cb[y][x] = v_org;
            mem_rec_cr[y][x] = v_rec; mem_org_cr[y][x] = v_org;
        end
    endtask

    task automatic run_dut(input string label);
        int cyc = 0;
        int cyc_seq = 0;
        int cyc_par = 0;
        logic seq_seen = 1'b0;
        logic par_seen = 1'b0;
        logic leg_seen = 1'b0;
        @(posedge clk);
        start = 1'b1;
        @(posedge clk);
        start = 1'b0;
        while ((!seq_seen || !par_seen || !leg_seen) && cyc < 30000) begin
            @(posedge clk);
            cyc++;
            if (done)     begin seq_seen = 1'b1; cyc_seq = cyc; end
            if (par_done) begin par_seen = 1'b1; cyc_par = cyc; end
            if (leg_done) begin leg_seen = 1'b1; end
        end
        @(posedge clk);
        if (!seq_seen) begin
            $display("[FAIL] %s: TIMEOUT!", label);
            total_errors++;
        end
        if (!par_seen) begin
            $display("[FAIL] %s: PARALLEL TIMEOUT!", label);
            total_errors++;
        end
        if (!leg_seen) begin
            $display("[FAIL] %s: LEGACY TIMEOUT!", label);
            total_errors++;
        end
        if (sao_type !== par_sao_type || eo_class !== par_eo_class ||
            eo_offset !== par_eo_offset || band_pos !== par_band_pos || bo_offset !== par_bo_offset ||
            sao_merge_left !== par_sao_merge_left || sao_merge_up !== par_sao_merge_up) begin
            $display("[FAIL] %s: PARALLEL MISMATCH seq(t=%b c=%b bp=%h m=%b%b) vs par(t=%b c=%b bp=%h m=%b%b)",
                     label, sao_type, eo_class, band_pos, sao_merge_left, sao_merge_up,
                     par_sao_type, par_eo_class, par_band_pos, par_sao_merge_left, par_sao_merge_up);
            total_errors++;
        end else begin
            $display("  [PAR CHECK] %s matched in %0d cyc (vs %0d cyc seq)", label, cyc_par, cyc_seq);
        end
        if (sao_merge_left === 1'b1 && sao_merge_up === 1'b1) begin
            $display("[FAIL] %s: Both sao_merge_left and sao_merge_up asserted simultaneously!", label);
            total_errors++;
        end
        // Mandatory norm checks across all tests
        if (sao_type[5:4] !== sao_type[3:2]) begin
            $display("[FAIL] %s: Cb/Cr sao_type mismatch %b vs %b", label, sao_type[3:2], sao_type[5:4]);
            total_errors++;
        end
        if (eo_class[5:4] !== eo_class[3:2]) begin
            $display("[FAIL] %s: Cb/Cr eo_class mismatch %b vs %b", label, eo_class[3:2], eo_class[5:4]);
            total_errors++;
        end
        for (int c = 0; c < 3; c++) begin
            for (int i = 0; i < 4; i++) begin
                logic signed [4:0] o = bo_offset[c*20 + i*5 +: 5];
                if (o < -15 || o > 15) begin
                    $display("[FAIL] %s: BO offset out of Safeguard #1 range [-15,15]: %0d", label, o);
                    total_errors++;
                end
            end
            if (eo_offset[c*25 + 10 +: 5] !== 5'sd0) begin
                $display("[FAIL] %s: EO cat2 offset != 0", label);
                total_errors++;
            end
        end
    endtask

    // Build zero-mean EO pattern orthogonal to other EO classes & BO
    // so only the target eo_class gets coherent valleys/peaks while other classes & BO gain 0.
    task automatic fill_eo_pattern(input int cls);
        fill_flat(10'd500, 10'd500);
        for (int y = 0; y < 64; y++) begin
            for (int x = 0; x < 64; x++) begin
                int u, v, d_sig, base_v;
                if (cls == 0 || cls == 1) begin
                    int phase = (cls == 0) ? (x % 3) : (y % 3);
                    mem_rec_y[y][x] = (phase == 1) ? 10'd494 : ((phase == 2) ? 10'd506 : 10'd500);
                    mem_org_y[y][x] = 10'd500;
                end else begin
                    // cls==2 (135 deg TL-BR): u=x+y varies by 2 along EO_2; v=x-y constant along EO_2
                    // cls==3 (45 deg TR-BL):  u=x-y varies by 2 along EO_3; v=x+y constant along EO_3
                    u = (cls == 2) ? (x + y) : (x - y + 96);
                    v = (cls == 2) ? (x - y + 96) : (x + y);
                    base_v = 500 + (((v & 1) != 0) ? 100 : -100);
                    d_sig  = ((u & 2) != 0) ? 10 : -10;
                    mem_rec_y[y][x] = base_v + d_sig;
                    mem_org_y[y][x] = base_v;
                end
            end
        end
        for (int y = 0; y < 32; y++) begin
            for (int x = 0; x < 32; x++) begin
                int u, v, d_sig, base_v;
                if (cls == 0 || cls == 1) begin
                    int phase = (cls == 0) ? (x % 3) : (y % 3);
                    mem_rec_cb[y][x] = (phase == 1) ? 10'd494 : ((phase == 2) ? 10'd506 : 10'd500);
                    mem_rec_cr[y][x] = mem_rec_cb[y][x];
                    mem_org_cb[y][x] = 10'd500;
                    mem_org_cr[y][x] = 10'd500;
                end else begin
                    u = (cls == 2) ? (x + y) : (x - y + 96);
                    v = (cls == 2) ? (x - y + 96) : (x + y);
                    base_v = 500 + (((v & 1) != 0) ? 100 : -100);
                    d_sig  = ((u & 2) != 0) ? 10 : -10;
                    mem_rec_cb[y][x] = base_v + d_sig;
                    mem_rec_cr[y][x] = base_v + d_sig;
                    mem_org_cb[y][x] = base_v;
                    mem_org_cr[y][x] = base_v;
                end
            end
        end
    endtask

    initial begin
        rst_n = 0;
        start = 0;
        ctu_x = 0; ctu_y = 0;
        frame_width_px = 12'd128; frame_height_px = 12'd128;
        ctu_qp = 6'd29;
        rec_resp_data = 0; org_resp_data = 0;
        leg_rec_resp_data = 0; leg_org_resp_data = 0;
        left_sao_valid = 1'b0; left_sao_type = 0; left_eo_class = 0; left_eo_offset = 0; left_band_pos = 0; left_bo_offset = 0;
        top_sao_valid  = 1'b0; top_sao_type  = 0; top_eo_class  = 0; top_eo_offset  = 0; top_band_pos  = 0; top_bo_offset  = 0;
        fill_flat(10'd512, 10'd512);
        repeat (5) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);

        $display("=== Starting Comprehensive SAO Stats RDO Verification ===");

        // Test 1: Zero distortion -> OFF
        ctu_x = 0; ctu_y = 0; ctu_qp = 6'd29;
        fill_flat(10'd512, 10'd512);
        run_dut("T1: Zero Distortion (OFF)");
        if (sao_type !== 6'b00_00_00) begin
            $display("[FAIL] T1: Exp sao_type=000000 got %b", sao_type);
            total_errors++;
        end else $display("[PASS] T1: Zero distortion selected OFF");

        // Test 2: Non-last CTU (0,0) -> BO clamped +15 on Y, ignores poisoned un-deblocked borders, C=OFF
        ctu_x = 0; ctu_y = 0; ctu_qp = 6'd29;
        fill_flat(10'd500, 10'd500); // C has 0 diff -> OFF
        for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) begin
            if (x >= 60 || y >= 60) begin
                mem_rec_y[y][x] = 10'd500;
                mem_org_y[y][x] = 10'd100; // -400 poison in un-deblocked border
            end else begin
                mem_rec_y[y][x] = 10'd500; // band 15
                mem_org_y[y][x] = 10'd540; // +40 -> clamped +15
            end
        end
        run_dut("T2: CTU(0,0) Y=BO(+15) border-skip, C=OFF");
        begin
            logic [4:0]  bp_y;
            logic [4:0]  bdiff;
            logic signed [4:0] yoff;
            bp_y  = band_pos[4:0];
            bdiff = 5'd15 - bp_y;
            yoff  = bo_offset[(bdiff[1:0])*5 +: 5];
            if (sao_type !== 6'b00_00_10 || bdiff >= 5'd4 || yoff !== 5'sd15) begin
                $display("[FAIL] T2: Exp sao_type=000010, band15=+15; got type=%b bp=%0d off=%0d",
                         sao_type, bp_y, yoff);
                total_errors++;
            end else $display("[PASS] T2: Non-last Y BO=+15 (clamped, border ignored) & joint C=OFF");
        end

        // Test 3: Non-last CTU (0,1) -> FULL_FRAME_EO_EN=1 picks EO_0 + Cb/Cr BO, while FULL_FRAME_EO_EN=0 suppresses EO
        ctu_x = 0; ctu_y = 1; ctu_qp = 6'd29;
        fill_eo_pattern(0); // EO_0 on Y; Cb/Cr overwritten below with BO (+8,-6)
        for (int y = 0; y < 32; y++) for (int x = 0; x < 32; x++) begin
            if (x >= 28) begin // un-deblocked right col of C since ctu_x=0
                mem_rec_cb[y][x] = 10'd995; mem_org_cb[y][x] = 10'd700;
                mem_rec_cr[y][x] = 10'd10;  mem_org_cr[y][x] = 10'd300;
            end else begin
                mem_rec_cb[y][x] = 10'd995; mem_org_cb[y][x] = 10'd1003; // band 31 -> +8
                mem_rec_cr[y][x] = 10'd10;  mem_org_cr[y][x] = 10'd4;    // band 0  -> -6
            end
        end
        run_dut("T3: CTU(0,1) causal no-EO + Cb/Cr BO");
        begin
            logic [4:0] dcb;
            logic [4:0] dcr;
            logic signed [4:0] off_cb;
            logic signed [4:0] off_cr;
            dcb = 5'd31 - band_pos[9:5];
            dcr = 5'd0  - band_pos[14:10];
            off_cb = bo_offset[20 + dcb[1:0]*5 +: 5];
            off_cr = bo_offset[40 + dcr[1:0]*5 +: 5];
            if (sao_type[1:0] !== 2'd1 || eo_class[1:0] !== 2'd0 || sao_type[5:2] !== 4'b10_10 ||
                dcb >= 5'd4 || dcr >= 5'd4 || off_cb !== 5'sd8 || off_cr !== -5'sd6 ||
                leg_sao_type[1:0] == 2'd1 || leg_sao_type[5:2] !== 4'b10_10) begin
                $display("[FAIL] T3: Exp FullFrame EO_0 on Y & Cb/Cr BO (+8,-6), legacy no-EO; got type=%b cls=%b leg_type=%b cb_bp=%0d(%0d) cr_bp=%0d(%0d)",
                         sao_type, eo_class, leg_sao_type, band_pos[9:5], off_cb, band_pos[14:10], off_cr);
                total_errors++;
            end else $display("[PASS] T3: CTU(0,1) picked Full-Frame EO_0 + Cb(+8)/Cr(-6) BO while legacy FULL_FRAME_EO_EN=0 suppressed EO");
        end

        // Test 4..7: Last CTU (1,1) -> All 4 EO classes (0, 1, 2, 3)
        ctu_x = 1; ctu_y = 1; ctu_qp = 6'd29;
        for (int cls = 0; cls < 4; cls++) begin
            fill_eo_pattern(cls);
            run_dut($sformatf("T4.%0d: Last CTU(1,1) EO_class=%0d", cls, cls));
            if (sao_type !== 6'b01_01_01 ||
                eo_class[1:0] !== cls[1:0] || eo_class[3:2] !== cls[1:0]) begin
                $display("[FAIL] T4.%0d: Exp sao_type=010101 eo_class=%0d, got type=%b cls_y=%0d cls_c=%0d",
                         cls, cls, sao_type, eo_class[1:0], eo_class[3:2]);
                total_errors++;
            end else begin
                logic signed [4:0] o0;
                logic signed [4:0] o1;
                logic signed [4:0] o3;
                logic signed [4:0] o4;
                o0 = eo_offset[4:0];
                o1 = eo_offset[9:5];
                o3 = eo_offset[19:15];
                o4 = eo_offset[24:20];
                if (o0 < 0 || o1 < 0 || o3 > 0 || o4 > 0 || (o0 == 0 && o4 == 0)) begin
                    $display("[FAIL] T4.%0d: Unexpected EO offsets {o4,o3,o1,o0}={%0d,%0d,%0d,%0d}",
                             cls, o4, o3, o1, o0);
                    total_errors++;
                end else begin
                    $display("[PASS] T4.%0d: Last CTU selected EO_%0d offsets={%0d,%0d,0,%0d,%0d}",
                             cls, cls, o4, o3, o1, o0);
                end
            end
        end

        // Test 8: QP Lambda sensitivity on weak 1-LSB BO signal
        ctu_x = 0; ctu_y = 0;
        fill_flat(10'd500, 10'd501); // diff=+1 on all pixels -> SSD gain = -3600 on Y
        ctu_qp = 6'd10; // low lambda=5.75 -> BO wins
        run_dut("T8a: Low QP=10 weak BO accepts");
        if (sao_type !== 6'b10_10_10) begin
            $display("[FAIL] T8a: Low QP=10 should accept 1-LSB BO, got %b", sao_type);
            total_errors++;
        end else $display("[PASS] T8a: Low QP=10 accepted weak BO");

        ctu_qp = 6'd51; // high lambda=74711 -> OFF wins
        run_dut("T8b: High QP=51 weak BO rejected to OFF");
        if (sao_type !== 6'b00_00_00) begin
            $display("[FAIL] T8b: High QP=51 should reject weak BO to OFF, got %b", sao_type);
            total_errors++;
        end else $display("[PASS] T8b: High QP=51 rejected weak BO to OFF");

        // Test 9a: SAO Merge Left (G-24): exact matching Left params win over standalone; wrong Left params do not merge
        ctu_x = 1; ctu_y = 0; ctu_qp = 6'd29;
        fill_eo_pattern(0);
        // Subcase 1: mismatching Left (OFF) -> merge must stay 0
        left_sao_valid = 1'b1; left_sao_type = 6'b00_00_00; left_eo_class = 6'd0; left_eo_offset = 75'd0; left_band_pos = 15'd0; left_bo_offset = 60'd0;
        top_sao_valid  = 1'b0; top_sao_type  = 6'd0; top_eo_class = 6'd0; top_eo_offset = 75'd0; top_band_pos = 15'd0; top_bo_offset = 60'd0;
        run_dut("T9a-neg: Mismatched Left (OFF) must NOT merge");
        if (sao_merge_left !== 1'b0 || sao_merge_up !== 1'b0 || sao_type[1:0] !== 2'd1) begin
            $display("[FAIL] T9a-neg: Exp merge=00 and EO_0, got merge=%b%b type=%b", sao_merge_left, sao_merge_up, sao_type);
            total_errors++;
        end else begin
            // Subcase 2: feed exact winning params from subcase 1 as Left neighbor -> must select MERGE_LEFT!
            left_sao_valid  = 1'b1;
            left_sao_type   = sao_type;
            left_eo_class   = eo_class;
            left_eo_offset  = eo_offset;
            left_band_pos   = band_pos;
            left_bo_offset  = bo_offset;
            run_dut("T9a-pos: Exact Left match -> MERGE_LEFT");
            if (sao_merge_left !== 1'b1 || sao_merge_up !== 1'b0) begin
                $display("[FAIL] T9a-pos: Exp sao_merge_left=1 sao_merge_up=0, got %b%b (type=%b)", sao_merge_left, sao_merge_up, sao_type);
                total_errors++;
            end else $display("[PASS] T9a: SAO Merge Left selected cleanly (and rejected mismatched Left)");
        end

        // Test 9b: SAO Merge Up (G-24): ctu(1,1) with Left=OFF (mismatched) and Top=matching EO_1 -> MERGE_UP
        ctu_x = 1; ctu_y = 1; ctu_qp = 6'd29;
        fill_eo_pattern(1);
        left_sao_valid = 1'b1; left_sao_type = 6'b00_00_00; left_eo_class = 6'd0; left_eo_offset = 75'd0; left_band_pos = 15'd0; left_bo_offset = 60'd0;
        top_sao_valid  = 1'b0; top_sao_type  = 6'd0; top_eo_class = 6'd0; top_eo_offset = 75'd0; top_band_pos = 15'd0; top_bo_offset = 60'd0;
        run_dut("T9b-baseline: Acquire EO_1 params");
        if (sao_merge_left !== 1'b0 || sao_merge_up !== 1'b0 || sao_type[1:0] !== 2'd1 || eo_class[1:0] !== 2'd1) begin
            $display("[FAIL] T9b-baseline: Exp merge=00 and EO_1, got merge=%b%b type=%b cls=%b", sao_merge_left, sao_merge_up, sao_type, eo_class);
            total_errors++;
        end else begin
            top_sao_valid  = 1'b1;
            top_sao_type   = sao_type;
            top_eo_class   = eo_class;
            top_eo_offset  = eo_offset;
            top_band_pos   = band_pos;
            top_bo_offset  = bo_offset;
            run_dut("T9b-pos: Exact Top match + Left OFF -> MERGE_UP");
            if (sao_merge_left !== 1'b0 || sao_merge_up !== 1'b1) begin
                $display("[FAIL] T9b-pos: Exp sao_merge_left=0 sao_merge_up=1, got %b%b (type=%b)", sao_merge_left, sao_merge_up, sao_type);
                total_errors++;
            end else $display("[PASS] T9b: SAO Merge Up selected cleanly");
        end
        left_sao_valid = 1'b0; top_sao_valid = 1'b0;

        $display("=== SAO Stats Verification Completed ===");
        if (total_errors == 0)
            $display(">> SUCCESS: All SAO Stats RDO tests passed with 0 errors!");
        else
            $display(">> FAILURE: %0d errors detected.", total_errors);

        $finish(total_errors != 0);
    end

endmodule
