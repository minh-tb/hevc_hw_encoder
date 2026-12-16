`timescale 1ns/1ps

//=============================================================================
// tb_inloop_full_eo_merge.sv
// Full end-to-end integration testbench for decoder_inloop_filters covering:
//   - G-25: Full-Frame 4-Class EO SAO RDO across ALL CTUs (non-last & last),
//           S_NBR_EO neighbor strip finishing (Left, Top, TL corner) in row-major order
//   - G-24: SAO Merge Left / Merge Up RDO and effective parameter application
//   - Active cross-CTU & intra-CTU deblocking before SAO + neighbor buffer updates
//   - Multiple resolutions: 128x128 (2x2 CTUs) and 176x144 (3x3 partial CTUs)
//   - Random out_ready backpressure during S_DB, S_NBR_EO, and S_DUMP
//   - Black-box 2-pass bit-exact golden verification (0 diffs across every pixel)
//=============================================================================
module tb_inloop_full_eo_merge #(parameter W=10, MONO=0, FORMAT=1);
    localparam integer PW = (W==10 && FORMAT==1) ? 10 : 12;
    localparam integer PEAK = (1<<W)-1;
    // Scale contrast with the deblocking thresholds. Preserve the original
    // 10-bit fixture and avoid excessive quantization of the 8-bit EO stimulus.
    function automatic integer stimulus(input integer v);
        stimulus = W==12 ? v*4 : W==8 ? v-384 : v;
    endfunction
    localparam [1:0] DEPTH_CODE=(W-8)/2;

    localparam int SX = FORMAT==3 ? 1:2;
    localparam int SY = FORMAT==1 ? 2:1;
    localparam int CW = 64/SX;
    localparam int CH = 64/SY;
    localparam bit CHECK_BANDS = (W == 8 && FORMAT == 3 && !MONO);
    bit match_chroma_bands;
    localparam int MAX_W = 192;
    localparam int MAX_H = 192;
    localparam int MAX_CTUS = 16;

    logic clk;
    logic rst_n;

    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    // DUT ports
    logic [5:0]  dut_ctu_x, dut_ctu_y;
    logic [12:0] dut_ctu_addr;
    logic [11:0] dut_frame_w, dut_frame_h;
    logic        dut_in_valid;
    logic [PW-1:0]  dut_in_pixel;
    logic [5:0]  dut_in_x, dut_in_y;
    logic [1:0]  dut_in_comp;
    logic        dut_orig_in_valid;
    logic [PW-1:0]  dut_orig_in_y, dut_orig_in_u, dut_orig_in_v;
    logic        dut_map_update_valid, dut_map_update_cbf_only;
    logic [5:0]  dut_map_update_x, dut_map_update_y;
    logic [2:0]  dut_map_update_size_log2;
    logic [1:0]  dut_map_update_comp;
    logic        dut_map_update_cbf, dut_map_update_pred_mode;
    logic [5:0]  dut_map_update_qp;
    logic [15:0] dut_map_update_mvx, dut_map_update_mvy;
    logic [2:0]  dut_map_update_ref_l0, dut_map_update_ref_l1;
    logic        dut_map_update_bi_pred;
    wire         dut_out_valid;
    logic        dut_out_ready;
    wire  [PW-1:0]  dut_out_pixel;
    wire  [1:0]  dut_out_comp;
    wire  [11:0] dut_out_abs_x, dut_out_abs_y;
    wire  [5:0]  dut_out_sao_type, dut_out_eo_class;
    wire  [74:0] dut_out_eo_offset;
    wire  [14:0] dut_out_band_pos;
    wire  [59:0] dut_out_bo_offset;
    wire         dut_out_sao_merge_left, dut_out_sao_merge_up;
    logic        dut_sao_enable;
    logic [5:0]  dut_ctu_qp;
    wire         dut_sao_stats_done, dut_inloop_ctu_done, dut_inloop_ready;

    decoder_inloop_filters #(
        .PIXEL_WIDTH(PW),
        .FRAME_WIDTH  (MAX_W),
        .FRAME_HEIGHT (MAX_H)
    ) u_dut (
        .depth_code(DEPTH_CODE),.monochrome(MONO != 0), .chroma_format(FORMAT[1:0]), .seq_clear(1'b0),
        .slice_heads(64'd1),.xheads(64'd1),.yheads(64'd1),
        .active_ctu_cols((dut_frame_w+63)>>6),.active_ctu_rows((dut_frame_h+63)>>6),
        .map_protected(1'b0),.map_update_mvx_l1(16'd0),.map_update_mvy_l1(16'd0),
        .beta_offset_div2(4'sd0),.tc_offset_div2(4'sd0),
        .pps_cb_qp_offset(5'sd0),.pps_cr_qp_offset(5'sd0),
        .map_update_rect_en(1'b0),.map_update_no_tu_ver(1'b0),.map_update_no_tu_hor(1'b0),
        .map_update_w_4x4(5'd0),.map_update_h_4x4(5'd0),
        .clk                  (clk),
        .rst_n                (rst_n),
        .ctu_x                (dut_ctu_x),
        .ctu_y                (dut_ctu_y),
        .ctu_addr             (dut_ctu_addr),
        .frame_width_px       (dut_frame_w),
        .frame_height_px      (dut_frame_h),
        .in_valid             (dut_in_valid),
        .in_pixel             (dut_in_pixel),
        .in_x                 (dut_in_x),
        .in_y                 (dut_in_y),
        .in_comp              (dut_in_comp),
        .orig_in_valid        (dut_orig_in_valid),
        .orig_in_y            (dut_orig_in_y),
        .orig_in_u            (dut_orig_in_u),
        .orig_in_v            (dut_orig_in_v),
        .map_update_valid     (dut_map_update_valid),
        .map_update_cbf_only  (dut_map_update_cbf_only),
        .map_update_x         (dut_map_update_x),
        .map_update_y         (dut_map_update_y),
        .map_update_size_log2 (dut_map_update_size_log2),
        .map_update_comp      (dut_map_update_comp),
        .map_update_cbf       (dut_map_update_cbf),
        .map_update_pred_mode (dut_map_update_pred_mode),
        .map_update_qp        (dut_map_update_qp),
        .map_update_mvx       (dut_map_update_mvx),
        .map_update_mvy       (dut_map_update_mvy),
        .map_update_ref_l0    (dut_map_update_ref_l0),
        .map_update_ref_l1    (dut_map_update_ref_l1),
        .map_update_bi_pred   (dut_map_update_bi_pred),
        .out_valid            (dut_out_valid),
        .out_ready            (dut_out_ready),
        .out_pixel            (dut_out_pixel),
        .out_comp             (dut_out_comp),
        .out_abs_x            (dut_out_abs_x),
        .out_abs_y            (dut_out_abs_y),
        .out_sao_type         (dut_out_sao_type),
        .out_eo_class         (dut_out_eo_class),
        .out_eo_offset        (dut_out_eo_offset),
        .out_band_pos         (dut_out_band_pos),
        .out_bo_offset        (dut_out_bo_offset),
        .out_sao_merge_left   (dut_out_sao_merge_left),
        .out_sao_merge_up     (dut_out_sao_merge_up),
        .sao_enable           (dut_sao_enable),
        .ctu_qp               (dut_ctu_qp),
        .sao_stats_done       (dut_sao_stats_done),
        .inloop_ctu_done      (dut_inloop_ctu_done),
        .inloop_ready         (dut_inloop_ready)
    );

    // Frame buffers
    logic [PW-1:0] rec_in_y  [0:MAX_H-1][0:MAX_W-1];
    logic [PW-1:0] rec_in_cb [0:MAX_H/SY-1][0:MAX_W/SX-1];
    logic [PW-1:0] rec_in_cr [0:MAX_H/SY-1][0:MAX_W/SX-1];
    logic [PW-1:0] org_in_y  [0:MAX_H-1][0:MAX_W-1];
    logic [PW-1:0] org_in_cb [0:MAX_H/SY-1][0:MAX_W/SX-1];
    logic [PW-1:0] org_in_cr [0:MAX_H/SY-1][0:MAX_W/SX-1];

    logic [PW-1:0] postdb_y  [0:MAX_H-1][0:MAX_W-1];
    logic [PW-1:0] postdb_cb [0:MAX_H/SY-1][0:MAX_W/SX-1];
    logic [PW-1:0] postdb_cr [0:MAX_H/SY-1][0:MAX_W/SX-1];

    logic [PW-1:0] dpb_y     [0:MAX_H-1][0:MAX_W-1];
    logic [PW-1:0] dpb_cb    [0:MAX_H/SY-1][0:MAX_W/SX-1];
    logic [PW-1:0] dpb_cr    [0:MAX_H/SY-1][0:MAX_W/SX-1];
    bit         dpb_wr_y  [0:MAX_H-1][0:MAX_W-1];
    bit         dpb_wr_cb [0:MAX_H/SY-1][0:MAX_W/SX-1];
    bit         dpb_wr_cr [0:MAX_H/SY-1][0:MAX_W/SX-1];

    // Captured CTU SAO parameters
    logic [5:0]  ctu_sao_type   [0:MAX_CTUS-1];
    logic [5:0]  ctu_eo_class   [0:MAX_CTUS-1];
    logic [74:0] ctu_eo_offset  [0:MAX_CTUS-1];
    logic [14:0] ctu_band_pos   [0:MAX_CTUS-1];
    logic [59:0] ctu_bo_offset  [0:MAX_CTUS-1];
    logic        ctu_merge_left [0:MAX_CTUS-1];
    logic        ctu_merge_up   [0:MAX_CTUS-1];

    // Capture control
    bit capture_pass1;
    bit capture_pass2;
    bit enable_bp;
    int cur_w, cur_h;
    int total_errors = 0;

    // Pseudo-random backpressure on out_ready during Pass 2
    logic [15:0] lfsr;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lfsr <= 16'hACE1;
            dut_out_ready <= 1'b1;
        end else begin
            lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
            if (enable_bp)
                dut_out_ready <= (lfsr[2:0] != 3'd0 && lfsr[2:0] != 3'd3); // ~75% ready with frequent stalls
            else
                dut_out_ready <= 1'b1;
        end
    end

    // Monitor output writes into postdb (Pass 1) or dpb (Pass 2)
    always @(posedge clk) begin
        if (rst_n && dut_out_valid && dut_out_ready) begin
            if (MONO && dut_out_comp!==0) $fatal(1,"chroma output in monochrome");
            if (capture_pass1) begin
                if (dut_out_comp == 2'd0) begin
                    if (dut_out_abs_x < cur_w && dut_out_abs_y < cur_h)
                        postdb_y[dut_out_abs_y][dut_out_abs_x] <= dut_out_pixel;
                end else if (dut_out_comp == 2'd1) begin
                    if (dut_out_abs_x < (cur_w / SX) && dut_out_abs_y < (cur_h / SY))
                        postdb_cb[dut_out_abs_y][dut_out_abs_x] <= dut_out_pixel;
                end else begin
                    if (dut_out_abs_x < (cur_w / SX) && dut_out_abs_y < (cur_h / SY))
                        postdb_cr[dut_out_abs_y][dut_out_abs_x] <= dut_out_pixel;
                end
            end else if (capture_pass2) begin
                if (dut_out_comp == 2'd0) begin
                    if (dut_out_abs_x >= cur_w || dut_out_abs_y >= cur_h) begin
                        $display("[FAIL] Out-of-bounds Y output abs=(%0d,%0d) for %0dx%0d",
                                 dut_out_abs_x, dut_out_abs_y, cur_w, cur_h);
                        total_errors++;
                    end else begin
                        dpb_y[dut_out_abs_y][dut_out_abs_x]    <= dut_out_pixel;
                        dpb_wr_y[dut_out_abs_y][dut_out_abs_x] <= 1'b1;
                    end
                end else if (dut_out_comp == 2'd1) begin
                    if (dut_out_abs_x >= (cur_w / SX) || dut_out_abs_y >= (cur_h / SY)) begin
                        $display("[FAIL] Out-of-bounds Cb output abs=(%0d,%0d) for %0dx%0d",
                                 dut_out_abs_x, dut_out_abs_y, cur_w, cur_h);
                        total_errors++;
                    end else begin
                        dpb_cb[dut_out_abs_y][dut_out_abs_x]    <= dut_out_pixel;
                        dpb_wr_cb[dut_out_abs_y][dut_out_abs_x] <= 1'b1;
                    end
                end else begin
                    if (dut_out_abs_x >= (cur_w / SX) || dut_out_abs_y >= (cur_h / SY)) begin
                        $display("[FAIL] Out-of-bounds Cr output abs=(%0d,%0d) for %0dx%0d",
                                 dut_out_abs_x, dut_out_abs_y, cur_w, cur_h);
                        total_errors++;
                    end else begin
                        dpb_cr[dut_out_abs_y][dut_out_abs_x]    <= dut_out_pixel;
                        dpb_wr_cr[dut_out_abs_y][dut_out_abs_x] <= 1'b1;
                    end
                end
            end
        end
    end

    // Helper functions for normative HEVC SAO golden reference
    function automatic int clip_pixel(input int v);
        if (v < 0) return 0;
        else if (v > PEAK) return PEAK;
        else return v;
    endfunction

    function automatic int sign3(input int a, input int b);
        if (a > b) return 1;
        else if (a < b) return -1;
        else return 0;
    endfunction

    function automatic logic [PW-1:0] apply_bo(
        input logic [PW-1:0]  pix,
        input logic [4:0]  bp,
        input logic [19:0] bo_vec
    );
        logic [4:0] bdiff;
        logic signed [4:0] off;
        bdiff = pix[W-1 -: 5] - bp;
        if (bdiff < 5'd4) begin
            case (bdiff[1:0])
                2'd0: off = bo_vec[4:0];
                2'd1: off = bo_vec[9:5];
                2'd2: off = bo_vec[14:10];
                2'd3: off = bo_vec[19:15];
            endcase
            return clip_pixel($signed({1'b0, pix}) + $signed(off));
        end else begin
            return pix;
        end
    endfunction

    function automatic logic [PW-1:0] apply_eo(
        input logic [PW-1:0]  pix,
        input logic [PW-1:0]  n0,
        input logic [PW-1:0]  n1,
        input logic [24:0] eo_vec
    );
        int cat;
        logic signed [4:0] off;
        cat = sign3(pix, n0) + sign3(pix, n1) + 2;
        case (cat)
            0: off = eo_vec[4:0];
            1: off = eo_vec[9:5];
            3: off = eo_vec[19:15];
            4: off = eo_vec[24:20];
            default: off = 5'sd0;
        endcase
        return clip_pixel($signed({1'b0, pix}) + $signed(off));
    endfunction

    // Pattern generator for a given CTU region:
    // mode: 0=EO_0, 1=EO_1, 2=EO_2, 3=EO_3, 4=BO (+10)
    task automatic fill_ctu_pattern(
        input int cx, input int cy, input int mode, input int base_val,
        input bit ortho_carrier = 1'b0
    );
        // Luma 64x64
        for (int y = 0; y < 64; y++) begin
            for (int x = 0; x < 64; x++) begin
                int ay = cy * 64 + y;
                int ax = cx * 64 + x;
                if (ay < MAX_H && ax < MAX_W) begin
                    int u, v, d_sig, bv, rv, ov;
                    if (mode == 0 || mode == 1) begin
                        int ph = (mode == 0) ? (x % 3) : (y % 3);
                        int ortho = (mode == 0) ? (y & 1) : (x & 1);
                        int amp = ortho_carrier ? 10 : 6;
                        bv = base_val + (ortho_carrier ? (ortho ? 80 : -80) : 0);
                        rv = bv + ((ph == 1) ? -amp : ((ph == 2) ? amp : 0));
                        ov = bv;
                    end else if (mode == 2 || mode == 3) begin
                        u  = (mode == 2) ? (x + y) : (x - y + 96);
                        v  = (mode == 2) ? (x - y + 96) : (x + y);
                        bv = base_val + (((v & 1) != 0) ? 100 : -100);
                        d_sig = ((u & 2) != 0) ? 10 : -10;
                        rv = bv + d_sig;
                        ov = bv;
                    end else begin
                        rv = base_val;
                        ov = base_val + 10;
                    end
                    rec_in_y[ay][ax] = stimulus(rv);
                    org_in_y[ay][ax] = stimulus(ov);
                end
            end
        end
        // Chroma 32x32
        for (int y = 0; y < CH; y++) begin
            for (int x = 0; x < CW; x++) begin
                int ay = cy*CH + y;
                int ax = cx*CW + x;
                if (ay < (MAX_H/SY) && ax < (MAX_W/SX)) begin
                    int u, v, d_sig, bv, rv, ov;
                    if (mode == 0 || mode == 1) begin
                        int ph = (mode == 0) ? (x % 3) : (y % 3);
                        int ortho = (mode == 0) ? (y & 1) : (x & 1);
                        int amp = ortho_carrier ? 10 : 6;
                        bv = (match_chroma_bands && mode == 0 ? 528 : base_val) +
                             (ortho_carrier ? (ortho ? 80 : -80) : 0);
                        rv = bv + ((ph == 1) ? -amp : ((ph == 2) ? amp : 0));
                        ov = bv;
                    end else if (mode == 2 || mode == 3) begin
                        u  = (mode == 2) ? (x + y) : (x - y + 96);
                        v  = (mode == 2) ? (x - y + 96) : (x + y);
                        bv = base_val + (((v & 1) != 0) ? 100 : -100);
                        d_sig = ((u & 2) != 0) ? 10 : -10;
                        rv = bv + d_sig;
                        ov = bv;
                    end else begin
                        rv = base_val;
                        ov = base_val + 10;
                    end
                    rec_in_cb[ay][ax] = stimulus(rv);
                    org_in_cb[ay][ax] = stimulus(ov);
                    rec_in_cr[ay][ax] = stimulus(rv);
                    org_in_cr[ay][ax] = stimulus(ov);
                end
            end
        end
    endtask


    // Original samples arrive one cycle after the corresponding reconstruction.
    // Check every write, including row transitions and the last beat of each plane.
    localparam int C_STRIDE = (PW > 10) ? 64 : 32;
    int orig_checks = 0;
    always @(posedge clk) begin : check_chroma_write
        int addr;
        bit bank;
        logic [1:0] comp;
        logic [PW-1:0] expected, stored;
        if (rst_n && dut_orig_in_valid && u_dut.in_valid_fill_d &&
                (u_dut.in_comp_d == 1 || u_dut.in_comp_d == 2)) begin
            addr = u_dut.in_y_d * C_STRIDE + u_dut.in_x_d;
            bank = u_dut.in_fill_bank_d;
            comp = u_dut.in_comp_d;
            expected = (comp == 1) ? dut_orig_in_u : dut_orig_in_v;
            @(negedge clk);
            if (comp == 1)
                stored = bank ? u_dut.orig_u_ram_1[addr] : u_dut.orig_u_ram_0[addr];
            else
                stored = bank ? u_dut.orig_v_ram_1[addr] : u_dut.orig_v_ram_0[addr];
            if ($isunknown(expected) || stored !== expected)
                $fatal(1, "Original chroma write bank=%0d comp=%0d addr=%0d got=%0d expected=%0d",
                       bank, comp, addr, stored, expected);
            orig_checks++;
        end
    end

    task automatic clear_inputs_and_reset();
        rst_n = 1'b0;
        dut_ctu_x = 0; dut_ctu_y = 0; dut_ctu_addr = 0;
        dut_frame_w = 0; dut_frame_h = 0;
        dut_in_valid = 1'b0; dut_in_pixel = 0; dut_in_x = 0; dut_in_y = 0; dut_in_comp = 0;
        dut_orig_in_valid = 1'b0; dut_orig_in_y = 0; dut_orig_in_u = 0; dut_orig_in_v = 0;
        dut_map_update_valid = 1'b0; dut_map_update_cbf_only = 1'b0;
        dut_map_update_x = 0; dut_map_update_y = 0;
        dut_map_update_size_log2 = 3'd4; dut_map_update_comp = 0;
        dut_map_update_cbf = 0; dut_map_update_pred_mode = 1'b1;
        dut_map_update_qp = 6'd32;
        dut_map_update_mvx = 0; dut_map_update_mvy = 0;
        dut_map_update_ref_l0 = 0; dut_map_update_ref_l1 = 0; dut_map_update_bi_pred = 0;
        dut_sao_enable = 1'b0;
        dut_ctu_qp = 6'd32;
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);
    endtask

    // Drive an entire frame through decoder_inloop_filters
    task automatic run_frame_pass(
        input int w, input int h, input bit sao_en, input bit collect_params
    );
        int ctu_cols = (w + 63) >> 6;
        int ctu_rows = (h + 63) >> 6;
        int idx;
        int timeout_cnt;

        cur_w = w;
        cur_h = h;
        dut_frame_w = w[11:0];
        dut_frame_h = h[11:0];
        dut_sao_enable = sao_en;
        dut_ctu_qp = 6'd32;

        idx = 0;
        for (int cy = 0; cy < ctu_rows; cy++) begin
            for (int cx = 0; cx < ctu_cols; cx++) begin
                bit stats_captured = 1'b0;
                int cw  = ((w - cx * 64) >= 64) ? 64 : (w - cx * 64);
                int ch  = ((h - cy * 64) >= 64) ? 64 : (h - cy * 64);
                int cwc = cw / SX;
                int chc = ch / SY;

                dut_ctu_x    = cx[5:0];
                dut_ctu_y    = cy[5:0];
                dut_ctu_addr = idx[12:0];

                timeout_cnt = 0;
                while (!dut_inloop_ready && timeout_cnt < 5000) begin
                    @(posedge clk);
                    timeout_cnt++;
                end
                if (!dut_inloop_ready) begin
                    $display("[FAIL] Timeout waiting inloop_ready on CTU %0d (%0d,%0d)", idx, cx, cy);
                    total_errors++;
                end

                // Feed 16x16 CU map (Intra, CBF=1, QP=32 -> strong/normal deblocking enabled)
                for (int by = 0; by < 64; by += 16) begin
                    for (int bx = 0; bx < 64; bx += 16) begin
                        @(negedge clk);
                        dut_map_update_valid     = 1'b1;
                        dut_map_update_x         = bx[5:0];
                        dut_map_update_y         = by[5:0];
                        dut_map_update_size_log2 = 3'd4;
                        dut_map_update_comp      = 2'd0;
                        dut_map_update_pred_mode = 1'b1;
                        dut_map_update_cbf       = 1'b1;
                        dut_map_update_qp        = 6'd32;
                    end
                end
                @(negedge clk);
                dut_map_update_valid = 1'b0;

                // Stream active cw x ch Y + cwc x chc Cb + cwc x chc Cr with 1-cycle staggered orig_in
                for (int y = 0; y < ch; y++) begin
                    for (int x = 0; x < cw; x++) begin
                        int ay = cy*64 + y;
                        int ax = cx*64 + x;
                        @(negedge clk);
                        dut_in_valid = 1'b1;
                        dut_in_comp  = 2'd0;
                        dut_in_x     = x[5:0];
                        dut_in_y     = y[5:0];
                        dut_in_pixel = rec_in_y[ay][ax];
                        dut_orig_in_valid = (x > 0 || y > 0);
                        if (x > 0) begin
                            dut_orig_in_y = org_in_y[ay][ax - 1];
                        end else if (y > 0) begin
                            dut_orig_in_y = org_in_y[ay - 1][cx*64 + cw - 1];
                        end
                    end
                end
                for (int y = 0; !MONO && y < chc; y++) begin
                    for (int x = 0; x < cwc; x++) begin
                        int ay = cy*CH + y;
                        int ax = cx*CW + x;
                        @(negedge clk);
                        dut_in_valid = 1'b1;
                        dut_in_comp  = 2'd1;
                        dut_in_x     = x[5:0];
                        dut_in_y     = y[5:0];
                        dut_in_pixel = rec_in_cb[ay][ax];
                        dut_orig_in_valid = 1'b1;
                        if (x == 0 && y == 0) begin
                            dut_orig_in_y = org_in_y[cy*64 + ch - 1][cx*64 + cw - 1];
                        end else if (x > 0) begin
                            dut_orig_in_u = org_in_cb[ay][ax - 1];
                        end else begin
                            dut_orig_in_u = org_in_cb[ay - 1][cx*CW + cwc - 1];
                        end
                    end
                end
                for (int y = 0; !MONO && y < chc; y++) begin
                    for (int x = 0; x < cwc; x++) begin
                        int ay = cy*CH + y;
                        int ax = cx*CW + x;
                        @(negedge clk);
                        dut_in_valid = 1'b1;
                        dut_in_comp  = 2'd2;
                        dut_in_x     = x[5:0];
                        dut_in_y     = y[5:0];
                        dut_in_pixel = rec_in_cr[ay][ax];
                        dut_orig_in_valid = 1'b1;
                        if (x == 0 && y == 0) begin
                            dut_orig_in_u = org_in_cb[cy*CH + chc - 1][cx*CW + cwc - 1];
                        end else if (x > 0) begin
                            dut_orig_in_v = org_in_cr[ay][ax - 1];
                        end else begin
                            dut_orig_in_v = org_in_cr[ay - 1][cx*CW + cwc - 1];
                        end
                    end
                end
                @(negedge clk);
                dut_in_valid      = 1'b0;
                dut_orig_in_valid = 1'b1;
                dut_orig_in_v     = org_in_cr[cy*CH + chc - 1][cx*CW + cwc - 1];
                @(negedge clk);
                dut_orig_in_valid = 1'b0;

                // Wait for CTU completion (latch SAO params when sao_stats_done fires or at inloop_ctu_done)
                timeout_cnt = 0;
                while (!dut_inloop_ctu_done && timeout_cnt < 200000) begin
                        if (MONO && timeout_cnt==40000) $fatal(1,"monochrome CTU never flushed");
                        if (MONO && dut_sao_stats_done && dut_out_sao_type[5:2]!==0)
                            $fatal(1,"unexpected chroma SAO");
                    @(posedge clk);
                    timeout_cnt++;
                    if (collect_params && (dut_sao_stats_done || (dut_inloop_ctu_done && !stats_captured))) begin
                        ctu_sao_type[idx]   = dut_out_sao_type;
                        ctu_eo_class[idx]   = dut_out_eo_class;
                        ctu_eo_offset[idx]  = dut_out_eo_offset;
                        ctu_band_pos[idx]   = dut_out_band_pos;
                        ctu_bo_offset[idx]  = dut_out_bo_offset;
                        ctu_merge_left[idx] = dut_out_sao_merge_left;
                        ctu_merge_up[idx]   = dut_out_sao_merge_up;
                        stats_captured      = 1'b1;
                    end
                end
                if (!dut_inloop_ctu_done) begin
                    $display("[FAIL] Timeout waiting inloop_ctu_done on CTU %0d (%0d,%0d)", idx, cx, cy);
                    total_errors++;
                end
                @(posedge clk);
                idx++;
            end
        end
        repeat (4) @(posedge clk);
    endtask

    // Normative full-frame SAO golden check against captured Pass-1 postdb frame
    task automatic verify_full_frame_golden(input string name, input int w, input int h);
        int ctu_cols = (w + 63) >> 6;
        int checked_y = 0, checked_cb = 0, checked_cr = 0;
        int diff_y = 0, diff_cb = 0, diff_cr = 0;
        int db_active_diffs = 0;

        // Confirm deblocking actually modified CTU border/interior pixels in Pass 1
        for (int ay = 0; ay < h; ay++) begin
            for (int ax = 0; ax < w; ax++) begin
                if (postdb_y[ay][ax] !== rec_in_y[ay][ax])
                    db_active_diffs++;
            end
        end
        if (db_active_diffs == 0) begin
            $display("[FAIL] %s: Deblocking had 0 effect on any pixel (test invalid!)", name);
            total_errors++;
        end

        // Verify Y plane bit-exact against normative HEVC SAO on postdb_y
        for (int ay = 0; ay < h; ay++) begin
            for (int ax = 0; ax < w; ax++) begin
                int cx = ax >> 6;
                int cy = ay >> 6;
                int ctu_i = cy * ctu_cols + cx;
                logic [1:0]  st = ctu_sao_type[ctu_i][1:0];
                logic [1:0]  ec = ctu_eo_class[ctu_i][1:0];
                logic [24:0] ev = ctu_eo_offset[ctu_i][24:0];
                logic [4:0]  bp = ctu_band_pos[ctu_i][4:0];
                logic [19:0] bv = ctu_bo_offset[ctu_i][19:0];
                logic [PW-1:0]  c_pix = postdb_y[ay][ax];
                logic [PW-1:0]  exp_p;

                if (!dpb_wr_y[ay][ax]) begin
                    if (diff_y < 10)
                        $display("[FAIL] %s Y missing pixel (%0d,%0d)", name, ax, ay);
                    diff_y++;
                    continue;
                end

                if (st == 2'd0) begin
                    exp_p = c_pix;
                end else if (st == 2'd2) begin
                    exp_p = apply_bo(c_pix, bp, bv);
                end else begin
                    bit pic_bnd = (ec == 2'd0 && (ax == 0 || ax == w - 1)) ||
                                  (ec == 2'd1 && (ay == 0 || ay == h - 1)) ||
                                  ((ec == 2'd2 || ec == 2'd3) && (ax == 0 || ax == w - 1 || ay == 0 || ay == h - 1));
                    if (pic_bnd) begin
                        exp_p = c_pix;
                    end else begin
                        logic [PW-1:0] n0, n1;
                        if      (ec == 2'd0) begin n0 = postdb_y[ay][ax-1];   n1 = postdb_y[ay][ax+1];   end
                        else if (ec == 2'd1) begin n0 = postdb_y[ay-1][ax];   n1 = postdb_y[ay+1][ax];   end
                        else if (ec == 2'd2) begin n0 = postdb_y[ay-1][ax-1]; n1 = postdb_y[ay+1][ax+1]; end
                        else                 begin n0 = postdb_y[ay-1][ax+1]; n1 = postdb_y[ay+1][ax-1]; end
                        exp_p = apply_eo(c_pix, n0, n1, ev);
                    end
                end
                checked_y++;
                if (dpb_y[ay][ax] !== exp_p) begin
                    if (diff_y < 16)
                        $display("[FAIL] %s Y mismatch (%0d,%0d) CTU(%0d,%0d) st=%0d ec=%0d: postdb=%0d dut=%0d exp=%0d",
                                 name, ax, ay, cx, cy, st, ec, c_pix, dpb_y[ay][ax], exp_p);
                    diff_y++;
                end
            end
        end

        // Verify Cb & Cr planes bit-exact
        for (int ay = 0; ay < (h / SY); ay++) begin
            for (int ax = 0; ax < (w / SX); ax++) begin
                int cx = ax / CW;
                int cy = ay / CH;
                int ctu_i = cy * ctu_cols + cx;
                for (int comp = 1; !MONO && comp <= 2; comp++) begin
                    logic [1:0]  st = ctu_sao_type[ctu_i][comp*2 +: 2];
                    logic [1:0]  ec = ctu_eo_class[ctu_i][comp*2 +: 2];
                    logic [24:0] ev = ctu_eo_offset[ctu_i][comp*25 +: 25];
                    logic [4:0]  bp = ctu_band_pos[ctu_i][comp*5 +: 5];
                    logic [19:0] bv = ctu_bo_offset[ctu_i][comp*20 +: 20];
                    logic [PW-1:0]  c_pix = (comp == 1) ? postdb_cb[ay][ax] : postdb_cr[ay][ax];
                    logic [PW-1:0]  dut_p = (comp == 1) ? dpb_cb[ay][ax]    : dpb_cr[ay][ax];
                    bit          wr_ok = (comp == 1) ? dpb_wr_cb[ay][ax] : dpb_wr_cr[ay][ax];
                    logic [PW-1:0]  exp_p;

                    if (!wr_ok) begin
                        if (comp == 1) diff_cb++; else diff_cr++;
                        continue;
                    end
                    if (st == 2'd0) begin
                        exp_p = c_pix;
                    end else if (st == 2'd2) begin
                        exp_p = apply_bo(c_pix, bp, bv);
                    end else begin
                        int wc = w / SX;
                        int hc = h / SY;
                        bit pic_bnd = (ec == 2'd0 && (ax == 0 || ax == wc - 1)) ||
                                      (ec == 2'd1 && (ay == 0 || ay == hc - 1)) ||
                                      ((ec == 2'd2 || ec == 2'd3) && (ax == 0 || ax == wc - 1 || ay == 0 || ay == hc - 1));
                        if (pic_bnd) begin
                            exp_p = c_pix;
                        end else begin
                            logic [PW-1:0] n0, n1;
                            if (comp == 1) begin
                                if      (ec == 2'd0) begin n0 = postdb_cb[ay][ax-1];   n1 = postdb_cb[ay][ax+1];   end
                                else if (ec == 2'd1) begin n0 = postdb_cb[ay-1][ax];   n1 = postdb_cb[ay+1][ax];   end
                                else if (ec == 2'd2) begin n0 = postdb_cb[ay-1][ax-1]; n1 = postdb_cb[ay+1][ax+1]; end
                                else                 begin n0 = postdb_cb[ay-1][ax+1]; n1 = postdb_cb[ay+1][ax-1]; end
                            end else begin
                                if      (ec == 2'd0) begin n0 = postdb_cr[ay][ax-1];   n1 = postdb_cr[ay][ax+1];   end
                                else if (ec == 2'd1) begin n0 = postdb_cr[ay-1][ax];   n1 = postdb_cr[ay+1][ax];   end
                                else if (ec == 2'd2) begin n0 = postdb_cr[ay-1][ax-1]; n1 = postdb_cr[ay+1][ax+1]; end
                                else                 begin n0 = postdb_cr[ay-1][ax+1]; n1 = postdb_cr[ay+1][ax-1]; end
                            end
                            exp_p = apply_eo(c_pix, n0, n1, ev);
                        end
                    end
                    if (comp == 1) begin
                        checked_cb++;
                        if (dut_p !== exp_p) begin
                            if (diff_cb < 10)
                                $display("[FAIL] %s Cb mismatch (%0d,%0d) st=%0d ec=%0d: postdb=%0d dut=%0d exp=%0d",
                                         name, ax, ay, st, ec, c_pix, dut_p, exp_p);
                            diff_cb++;
                        end
                    end else begin
                        checked_cr++;
                        if (dut_p !== exp_p) begin
                            if (diff_cr < 10)
                                $display("[FAIL] %s Cr mismatch (%0d,%0d) st=%0d ec=%0d: postdb=%0d dut=%0d exp=%0d",
                                         name, ax, ay, st, ec, c_pix, dut_p, exp_p);
                            diff_cr++;
                        end
                    end
                end
            end
        end

        total_errors += diff_y + diff_cb + diff_cr;
        if (diff_y == 0 && diff_cb == 0 && diff_cr == 0) begin
            $display("[PASS] %s: %0dx%0d bit-exact 0 diffs (Y=%0d Cb=%0d Cr=%0d, active_db_diffs=%0d)",
                     name, w, h, checked_y, checked_cb, checked_cr, db_active_diffs);
        end else begin
            $display("[FAIL] %s: diffs Y=%0d Cb=%0d Cr=%0d", name, diff_y, diff_cb, diff_cr);
        end
    endtask

    task automatic init_dpb_tracking(input int w, input int h);
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) begin
                dpb_y[y][x] = 10'd0;
                dpb_wr_y[y][x] = 1'b0;
            end
        for (int y = 0; y < (h / SY); y++)
            for (int x = 0; x < (w / SX); x++) begin
                dpb_cb[y][x] = 10'd0; dpb_wr_cb[y][x] = 1'b0;
                dpb_cr[y][x] = 10'd0; dpb_wr_cr[y][x] = 1'b0;
            end
    endtask

    initial begin
        capture_pass1 = 1'b0;
        capture_pass2 = 1'b0;
        enable_bp     = 1'b0;
        cur_w = 128; cur_h = 128;

        $display("=== Starting decoder_inloop_filters G-24 + G-25 Full-Frame EO + Merge TB ===");

        // ---------------------------------------------------------------------
        // Test A: 128x128 (2x2 CTUs) - EO_0, EO_1, MERGE_LEFT, MERGE_UP + DB + Backpressure
        //   CTU(0,0): EO_0 (base 496 -> 490..502 in single band 15) -> non-last EO_0
        //   CTU(1,0): EO_0 (base 528 -> 522..534 in single band 16) -> DB across x=63|64 + MERGE_LEFT
        //   CTU(0,1): EO_1 (base 464 -> 458..470 in single band 14) -> DB across y=63|64, standalone EO_1
        //   CTU(1,1): EO_0 (base 528) -> DB on both edges + MERGE_UP (+ S_NBR_EO TL corner!)
        // ---------------------------------------------------------------------
        // At 8-bit 4:4:4, Cb/Cr select band offset. First exercise a true
        // left merge with matching chroma bands and the same luma edge.
        // Replay the original distinct bands as a negative merge control.
        for (int pass_idx = 0; pass_idx <= CHECK_BANDS; pass_idx++) begin
            match_chroma_bands = CHECK_BANDS && (pass_idx == 0);
            fill_ctu_pattern(0, 0, 0, 496);
            fill_ctu_pattern(1, 0, 0, 528);
            fill_ctu_pattern(0, 1, 1, 464);
            fill_ctu_pattern(1, 1, 0, 528);

            // Pass 1: sao_enable=0 -> exact black-box post-DB frame
            clear_inputs_and_reset();
            enable_bp     = 1'b0;
            capture_pass1 = 1'b1;
            run_frame_pass(128, 128, 1'b0, 1'b0);
            capture_pass1 = 1'b0;

            // Pass 2: sao_enable=1 + random out_ready backpressure
            clear_inputs_and_reset();
            init_dpb_tracking(128, 128);
            enable_bp     = 1'b1;
            capture_pass2 = 1'b1;
            run_frame_pass(128, 128, 1'b1, 1'b1);
            capture_pass2 = 1'b0;
            enable_bp     = 1'b0;

            for (int i = 0; i < 4; i++) begin
                $display("  [128x128 CTU%0d] type=%b eo_cls=%b merge={L:%b,U:%b}",
                         i, ctu_sao_type[i], ctu_eo_class[i], ctu_merge_left[i], ctu_merge_up[i]);
            end
            if (ctu_sao_type[0][1:0] !== 2'd1 || ctu_eo_class[0][1:0] !== 2'd0) begin
                $display("[FAIL] 128x128 CTU(0,0): Exp EO_0, got type=%b cls=%b", ctu_sao_type[0], ctu_eo_class[0]);
                total_errors++;
            end
            if (CHECK_BANDS && !match_chroma_bands) begin
                if (ctu_sao_type[0][5:2] !== 4'b1010 || ctu_sao_type[1][5:2] !== 4'b1010 ||
                        ctu_band_pos[0][14:5] !== {5'd11,5'd11} ||
                        ctu_band_pos[1][14:5] !== {5'd15,5'd15} ||
                        {ctu_merge_left[1],ctu_merge_up[1]} !== 2'b00)
                    $fatal(1, "Disjoint Cb/Cr bands must code fresh BO parameters");
            end else if (ctu_merge_left[1] !== 1'b1 || ctu_merge_up[1] !== 1'b0) begin
                $display("[FAIL] 128x128 CTU(1,0): Exp MERGE_LEFT=1 MERGE_UP=0, got %b%b", ctu_merge_left[1], ctu_merge_up[1]);
                total_errors++;
            end
            if (ctu_sao_type[2][1:0] !== 2'd1 || ctu_eo_class[2][1:0] !== 2'd1 || ctu_merge_left[2] || ctu_merge_up[2]) begin
                $display("[FAIL] 128x128 CTU(0,1): Exp standalone EO_1, got type=%b cls=%b m=%b%b",
                         ctu_sao_type[2], ctu_eo_class[2], ctu_merge_left[2], ctu_merge_up[2]);
                total_errors++;
            end
            if (ctu_merge_left[3] !== 1'b0 || ctu_merge_up[3] !== 1'b1) begin
                $display("[FAIL] 128x128 CTU(1,1): Exp MERGE_LEFT=0 MERGE_UP=1, got %b%b", ctu_merge_left[3], ctu_merge_up[3]);
                total_errors++;
            end
            verify_full_frame_golden("FrameA_128x128_EO_Merge_BP", 128, 128);
        end
        match_chroma_bands = 0;

        // ---------------------------------------------------------------------
        // Test B: 176x144 (3x3 CTUs) - All 4 EO classes + BO + Partial Right/Bottom + Merge
        //   (0,0)=EO_2  (1,0)=EO_3  (2,0)=EO_3 (MERGE_LEFT on partial W=48)
        //   (0,1)=EO_0  (1,1)=EO_1  (2,1)=EO_1 (MERGE_LEFT on partial W=48)
        //   (0,2)=BO    (1,2)=EO_1  (2,2)=EO_3 (bottom partial H=16; (1,2) MERGE_UP)
        // ---------------------------------------------------------------------
        fill_ctu_pattern(0, 0, 2, 500, 1'b1);
        fill_ctu_pattern(1, 0, 3, 500, 1'b1);
        fill_ctu_pattern(2, 0, 3, 500, 1'b1);
        fill_ctu_pattern(0, 1, 0, 500, 1'b1);
        fill_ctu_pattern(1, 1, 1, 528, 1'b1);
        fill_ctu_pattern(2, 1, 1, 528, 1'b1);
        fill_ctu_pattern(0, 2, 4, 400, 1'b0);
        fill_ctu_pattern(1, 2, 1, 528, 1'b1);
        fill_ctu_pattern(2, 2, 3, 500, 1'b1);

        clear_inputs_and_reset();
        enable_bp     = 1'b0;
        capture_pass1 = 1'b1;
        run_frame_pass(176, 144, 1'b0, 1'b0);
        capture_pass1 = 1'b0;

        clear_inputs_and_reset();
        init_dpb_tracking(176, 144);
        enable_bp     = 1'b1;
        capture_pass2 = 1'b1;
        run_frame_pass(176, 144, 1'b1, 1'b1);
        capture_pass2 = 1'b0;
        enable_bp     = 1'b0;

        for (int i = 0; i < 9; i++) begin
            $display("  [176x144 CTU%0d] type=%b eo_cls=%b merge={L:%b,U:%b}",
                     i, ctu_sao_type[i], ctu_eo_class[i], ctu_merge_left[i], ctu_merge_up[i]);
        end
        if (ctu_sao_type[0][1:0] !== 2'd1 || ctu_eo_class[0][1:0] !== 2'd2) begin
            $display("[FAIL] 176x144 CTU(0,0): Exp EO_2"); total_errors++;
        end
        if (ctu_sao_type[1][1:0] !== 2'd1 || ctu_eo_class[1][1:0] !== 2'd3) begin
            $display("[FAIL] 176x144 CTU(1,0): Exp EO_3"); total_errors++;
        end
        if (ctu_merge_left[2] !== 1'b1) begin
            $display("[FAIL] 176x144 CTU(2,0): Exp MERGE_LEFT=1"); total_errors++;
        end
        if (ctu_sao_type[3][1:0] !== 2'd1 || ctu_eo_class[3][1:0] !== 2'd0) begin
            $display("[FAIL] 176x144 CTU(0,1): Exp EO_0"); total_errors++;
        end
        if (ctu_sao_type[4][1:0] !== 2'd1 || ctu_eo_class[4][1:0] !== 2'd1) begin
            $display("[FAIL] 176x144 CTU(1,1): Exp EO_1"); total_errors++;
        end
        if (ctu_merge_left[5] !== 1'b1) begin
            $display("[FAIL] 176x144 CTU(2,1): Exp MERGE_LEFT=1"); total_errors++;
        end
        if (ctu_sao_type[6][1:0] !== 2'd2) begin
            $display("[FAIL] 176x144 CTU(0,2): Exp BO"); total_errors++;
        end
        if (ctu_merge_up[7] !== 1'b1) begin
            $display("[FAIL] 176x144 CTU(1,2): Exp MERGE_UP=1"); total_errors++;
        end
        verify_full_frame_golden("FrameB_176x144_All4EO_Partial_Merge_BP", 176, 144);

        if (orig_checks != (MONO ? 0 : 4*((1+CHECK_BANDS)*128*128 + 176*144)/(SX*SY)))
            $fatal(1, "Unexpected number of original chroma writes %0d", orig_checks);
        $display("Checked %0d original chroma writes", orig_checks);
        $display("=== Full-Frame EO + Merge Verification Completed ===");
        if (total_errors == 0)
            $display("PASS full-frame deblocking, EO and merge with backpressure");
        else
            $display(">> FAILURE: %0d errors detected.", total_errors);
        $finish(total_errors != 0);
    end

endmodule
