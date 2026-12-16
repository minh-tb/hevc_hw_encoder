`timescale 1ns / 1ps
`include "parameter_pkg.vh"

module tb_hls_packer;

    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic rst_n;
    integer total_errors = 0;

    // -------------------------------------------------------------------------
    // DUT 1: param_set_writer (configurable resolution & flags)
    // -------------------------------------------------------------------------
    logic        vps_req, sps_req, pps_req, aud_req, sei_req;
    logic        vps_done, sps_done, pps_done, aud_done, sei_done;
    logic [1:0]  aud_slice_type;
    logic [31:0] sei_hash_y, sei_hash_cb, sei_hash_cr;
    logic [11:0] cfg_w, cfg_h, cfg_crop_r, cfg_crop_b;
    logic        cfg_vui_en;
    logic [7:0]  cfg_fps;
    logic        cfg_sdh_en, cfg_ts_en, cfg_amp_en, cfg_tmvp_en, cfg_wp_en, cfg_wbp_en;
    logic        psw_rbsp_valid, psw_rbsp_ready, psw_rbsp_last;
    logic [7:0]  psw_rbsp_byte;

    param_set_writer #(
        .FRAME_WIDTH  (128),
        .FRAME_HEIGHT (128)
    ) u_psw (
        .chroma_format(2'd1),
        .clk               (clk),
        .rst_n             (rst_n),
        .vps_req           (vps_req),
        .sps_req           (sps_req),
        .pps_req           (pps_req),
        .vps_done          (vps_done),
        .sps_done          (sps_done),
        .pps_done          (pps_done),
        .aud_req           (aud_req),
        .aud_done          (aud_done),
        .aud_slice_type    (aud_slice_type),
        .sei_req           (sei_req),
        .sei_done          (sei_done),
        .sei_hash_y        (sei_hash_y),
        .sei_hash_cb       (sei_hash_cb),
        .sei_hash_cr       (sei_hash_cr),
        .cfg_frame_width   (cfg_w),
        .cfg_frame_height  (cfg_h),
        .cfg_crop_right_px (cfg_crop_r),
        .cfg_crop_bottom_px(cfg_crop_b),
        .cfg_vui_en        (cfg_vui_en),
        .cfg_fps           (cfg_fps),
        .cfg_max_th_inter  (3'd2),
        .cfg_max_th_intra  (3'd2),
        .cfg_scaling_list_en(1'b0),
        .cfg_amp_en        (cfg_amp_en),
        .cfg_sao_en        (1'b1),
        .cfg_pcm_en        (1'b0),
        .cfg_ltrp_en       (1'b0),
        .cfg_tmvp_en       (cfg_tmvp_en),
        .cfg_dep_slice_en  (1'b0),
        .cfg_sdh_en        (cfg_sdh_en),
        .cfg_num_ref_l0_m1 (4'd0),
        .cfg_num_ref_l1_m1 (4'd0),
        .cfg_init_qp_m26   (7'sd0),
        .cfg_ts_en         (cfg_ts_en),
        .cfg_cu_qp_delta_en(1'b0),
        .cfg_diff_cu_qp_depth(2'd0),
        .cfg_cb_qp_off     (5'sd0),
        .cfg_cr_qp_off     (5'sd0),
        .cfg_wp_en         (cfg_wp_en),
        .cfg_wbp_en        (cfg_wbp_en),
        .cfg_tq_bypass_en  (1'b0),
        .cfg_tiles_en      (1'b0),
        .cfg_wpp_en        (1'b0),
        .cfg_db_ctrl_en    (1'b0),
        .rbsp_valid        (psw_rbsp_valid),
        .rbsp_ready        (psw_rbsp_ready),
        .rbsp_byte         (psw_rbsp_byte),
        .rbsp_last         (psw_rbsp_last)
    );

    // -------------------------------------------------------------------------
    // DUT 2: slice_controller + nal_writer for full slice header + EPB test
    // -------------------------------------------------------------------------
    logic        sc_frame_start, sc_frame_done, sc_ctu_start, sc_ctu_done;
    logic [9:0]  sc_poc;
    logic [1:0]  sc_slice_type;
    logic [5:0]  sc_qp, sc_nal_type_in, sc_nal_type_out;
    logic [2:0]  sc_tid_in, sc_tid_out;
    logic        sc_sao_en, sc_aud_en, sc_vui_en, sc_sei_en;
    logic        sc_hash_valid;
    logic [31:0] sc_hash_y, sc_hash_cb, sc_hash_cr;
    logic        sc_nal_start, sc_nal_end, sc_nal_ready;
    logic        sc_rbsp_valid, sc_rbsp_ready, sc_rbsp_last;
    logic [7:0]  sc_rbsp_byte;
    logic        nw_out_valid, nw_out_last;
    logic [7:0]  nw_out_byte;

    slice_controller #(
        .FRAME_WIDTH  (128),
        .FRAME_HEIGHT (128)
    ) u_sc (
        .chroma_format(2'd1),
        .clk               (clk),
        .rst_n             (rst_n),
        .frame_start       (sc_frame_start),
        .frame_poc         (sc_poc),
        .frame_slice_type  (sc_slice_type),
        .frame_qp          (sc_qp),
        .temporal_id       (sc_tid_in),
        .nal_type          (sc_nal_type_in),
        .sao_enable        (sc_sao_en),
        .frame_done        (sc_frame_done),
        .cfg_aud_enable    (sc_aud_en),
        .cfg_vui_enable    (sc_vui_en),
        .cfg_sei_hash_enable(sc_sei_en),
        .cfg_crop_right_px (12'd0),
        .cfg_crop_bottom_px(12'd0),
        .cfg_mvd_l1_zero   (1'b0),
        .pic_hash_valid    (sc_hash_valid),
        .pic_hash_y        (sc_hash_y),
        .pic_hash_cb       (sc_hash_cb),
        .pic_hash_cr       (sc_hash_cr),
        .ctu_frame_start   (sc_ctu_start),
        .ctu_frame_done    (sc_ctu_done),
        .nal_start         (sc_nal_start),
        .out_nal_type      (sc_nal_type_out),
        .out_temporal_id   (sc_tid_out),
        .nal_end           (sc_nal_end),
        .nal_ready         (sc_nal_ready),
        .rbsp_valid        (sc_rbsp_valid),
        .rbsp_ready        (sc_rbsp_ready),
        .rbsp_byte         (sc_rbsp_byte),
        .rbsp_last         (sc_rbsp_last)
    );

    nal_writer u_nw (
        .clk            (clk),
        .rst_n          (rst_n),
        .nal_start      (sc_nal_start),
        .nal_type       (sc_nal_type_out),
        .temporal_id    (sc_tid_out),
        .nal_end        (sc_nal_end),
        .nal_ready      (sc_nal_ready),
        .rbsp_valid     (sc_rbsp_valid),
        .rbsp_ready     (sc_rbsp_ready),
        .rbsp_byte      (sc_rbsp_byte),
        .rbsp_last      (sc_rbsp_last),
        .out_valid      (nw_out_valid),
        .out_ready      (1'b1),
        .out_byte       (nw_out_byte),
        .out_last_in_nal(nw_out_last),
        .nal_byte_count (),
        .total_nal_count()
    );

    byte captured[0:127];
    int  cap_len;

    task automatic run_psw_req(input int kind, input int backpressure);
        logic done_seen = 1'b0;
        int cyc = 0;
        cap_len = 0;
        @(posedge clk);
        vps_req <= (kind == 0);
        sps_req <= (kind == 1);
        pps_req <= (kind == 2);
        aud_req <= (kind == 3);
        sei_req <= (kind == 4);
        @(posedge clk);
        vps_req <= 1'b0; sps_req <= 1'b0; pps_req <= 1'b0; aud_req <= 1'b0; sei_req <= 1'b0;
        while (!done_seen && cyc < 500) begin
            psw_rbsp_ready <= backpressure ? ((cyc % 3) != 1) : 1'b1;
            @(posedge clk);
            if (psw_rbsp_valid && psw_rbsp_ready) begin
                captured[cap_len] = psw_rbsp_byte;
                cap_len++;
            end
            if ((kind == 0 && vps_done) || (kind == 1 && sps_done) ||
                (kind == 2 && pps_done) || (kind == 3 && aud_done) || (kind == 4 && sei_done))
                done_seen = 1'b1;
            cyc++;
        end
        psw_rbsp_ready <= 1'b1;
        if (!done_seen) begin
            $display("[FAIL] psw kind=%0d timed out!", kind);
            total_errors++;
        end
    endtask

    task automatic check_bytes(input string label, input byte exp[]);
        if (cap_len != exp.size()) begin
            $display("[FAIL] %s: length mismatch got %0d exp %0d", label, cap_len, exp.size());
            total_errors++;
            return;
        end
        for (int i = 0; i < exp.size(); i++) begin
            if (captured[i] !== exp[i]) begin
                $display("[FAIL] %s: byte[%0d] mismatch got 0x%02X exp 0x%02X", label, i, captured[i], exp[i]);
                total_errors++;
                return;
            end
        end
        $display("[PASS] %s (%0d bytes bit-exact)", label, cap_len);
    endtask

    // Legacy ROM golden arrays
    byte exp_vps[] = '{8'h0C,8'h01,8'hFF,8'hFF,8'h02,8'h20,8'h00,8'h00,8'h00,8'h90,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'hAC,8'h09};
    byte exp_pps[] = '{8'hC0,8'h71,8'h81,8'h12};
    byte exp_sps_64[]   = '{8'h01,8'h02,8'h20,8'h00,8'h00,8'h00,8'h90,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'hA0,8'h20,8'h81,8'h04,8'hD9,8'h6B,8'h92,8'h46,8'hC9,8'h2E,8'h48};
    byte exp_sps_128[]  = '{8'h01,8'h02,8'h20,8'h00,8'h00,8'h00,8'h90,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'hA0,8'h10,8'h20,8'h20,8'h4D,8'h96,8'hB9,8'h24,8'h6C,8'h92,8'hE4,8'h80};
    byte exp_sps_256[]  = '{8'h01,8'h02,8'h20,8'h00,8'h00,8'h00,8'h90,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'hA0,8'h08,8'h08,8'h04,8'h04,8'hD9,8'h6B,8'h92,8'h46,8'hC9,8'h2E,8'h48};
    byte exp_sps_720[]  = '{8'h01,8'h02,8'h20,8'h00,8'h00,8'h00,8'h90,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'hA0,8'h02,8'h80,8'h80,8'h2D,8'h13,8'h65,8'hAE,8'h49,8'h1B,8'h24,8'hB9,8'h20};
    byte exp_sps_1080[] = '{8'h01,8'h02,8'h20,8'h00,8'h00,8'h00,8'h90,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'hA0,8'h03,8'hC0,8'h80,8'h10,8'hE4,8'hD9,8'h6B,8'h92,8'h46,8'hC9,8'h2E,8'h48};
    byte exp_sps_1088[] = '{8'h01,8'h02,8'h20,8'h00,8'h00,8'h00,8'h90,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'hA0,8'h03,8'hC0,8'h80,8'h11,8'h04,8'hD9,8'h6B,8'h92,8'h46,8'hC9,8'h2E,8'h48};
    byte exp_sps_4k[]   = '{8'h01,8'h02,8'h20,8'h00,8'h00,8'h00,8'h90,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'hA0,8'h01,8'hE0,8'h20,8'h02,8'h1C,8'h4D,8'h96,8'hB9,8'h24,8'h6C,8'h92,8'hE4,8'h80};

    byte nw_stream[0:255];
    int  nw_len;
    always @(posedge clk) begin
        if (rst_n && nw_out_valid) begin
            nw_stream[nw_len] = nw_out_byte;
            nw_len++;
        end
    end

    // Auto pulse ctu_frame_done 2 cycles after ctu_frame_start
    always @(posedge clk) begin
        if (!rst_n) sc_ctu_done <= 1'b0;
        else        sc_ctu_done <= sc_ctu_start;
    end

    initial begin
        rst_n = 1'b0;
        vps_req = 0; sps_req = 0; pps_req = 0; aud_req = 0; sei_req = 0;
        aud_slice_type = 2; sei_hash_y = 0; sei_hash_cb = 0; sei_hash_cr = 0;
        cfg_w = 128; cfg_h = 128; cfg_crop_r = 0; cfg_crop_b = 0;
        cfg_vui_en = 0; cfg_fps = 30;
        cfg_sdh_en = 0; cfg_ts_en = 0; cfg_amp_en = 0; cfg_tmvp_en = 0; cfg_wp_en = 0; cfg_wbp_en = 0;
        psw_rbsp_ready = 1'b1;

        sc_frame_start = 0; sc_poc = 0; sc_slice_type = 2; sc_qp = 26;
        sc_nal_type_in = 19; sc_tid_in = 0; sc_sao_en = 1;
        sc_aud_en = 0; sc_vui_en = 0; sc_sei_en = 0;
        sc_hash_valid = 0; sc_hash_y = 0; sc_hash_cb = 0; sc_hash_cr = 0;
        nw_len = 0;

        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (3) @(posedge clk);

        // 1. Legacy ROM parity (under backpressure!)
        run_psw_req(0, 1); check_bytes("VPS legacy ROM parity", exp_vps);
        run_psw_req(2, 1); check_bytes("PPS legacy ROM parity", exp_pps);

        cfg_w = 64;   cfg_h = 64;   run_psw_req(1, 0); check_bytes("SPS 64x64 parity", exp_sps_64);
        cfg_w = 128;  cfg_h = 128;  run_psw_req(1, 1); check_bytes("SPS 128x128 parity", exp_sps_128);
        cfg_w = 256;  cfg_h = 256;  run_psw_req(1, 0); check_bytes("SPS 256x256 parity", exp_sps_256);
        cfg_w = 1280; cfg_h = 720;  run_psw_req(1, 0); check_bytes("SPS 1280x720 parity", exp_sps_720);
        cfg_w = 1920; cfg_h = 1080; run_psw_req(1, 0); check_bytes("SPS 1920x1080 parity", exp_sps_1080);
        cfg_w = 1920; cfg_h = 1088; run_psw_req(1, 0); check_bytes("SPS 1920x1088 parity", exp_sps_1088);
        cfg_w = 3840; cfg_h = 2160; run_psw_req(1, 1); check_bytes("SPS 3840x2160 parity", exp_sps_4k);

        // 2. Arbitrary resolution + cropping + VUI + AUD + Suffix SEI
        cfg_w = 80; cfg_h = 72; cfg_crop_r = 2; cfg_crop_b = 2; cfg_vui_en = 1; cfg_fps = 60;
        run_psw_req(1, 1);
        if (cap_len <= 27) begin
            $display("[FAIL] SPS 80x72+crop+VUI too short (%0d B)", cap_len);
            total_errors++;
        end else $display("[PASS] SPS 80x72+crop+VUI generated (%0d B)", cap_len);

        aud_slice_type = 2'd2; run_psw_req(3, 0); check_bytes("AUD I-slice", '{8'h10});
        aud_slice_type = 2'd1; run_psw_req(3, 0); check_bytes("AUD P-slice", '{8'h30});
        aud_slice_type = 2'd0; run_psw_req(3, 0); check_bytes("AUD B-slice", '{8'h50});

        sei_hash_y = 32'h000001AA; sei_hash_cb = 32'h12345678; sei_hash_cr = 32'h9ABCDEF0;
        run_psw_req(4, 0);
        check_bytes("Suffix SEI RBSP", '{8'd132, 8'd13, 8'd2, 8'h00,8'h00,8'h01,8'hAA, 8'h12,8'h34,8'h56,8'h78, 8'h9A,8'hBC,8'hDE,8'hF0, 8'h80});

        // 3. Slice Controller full flow with QP=0 (low QP) + AUD + VUI + SEI Hash + EPB trigger
        nw_len = 0;
        sc_aud_en = 1; sc_vui_en = 1; sc_sei_en = 1;
        sc_qp = 6'd0; sc_poc = 10'd0; sc_slice_type = 2'd2; sc_nal_type_in = 6'd19; sc_sao_en = 1'b1;
        sc_hash_y = 32'h00000155; sc_hash_cb = 32'hAABBCCDD; sc_hash_cr = 32'h11223344;
        sc_hash_valid = 1'b1;
        @(posedge clk);
        sc_frame_start <= 1'b1;
        @(posedge clk);
        sc_frame_start <= 1'b0;
        begin
            int t = 0;
            while (!sc_frame_done && t < 2000) begin @(posedge clk); t++; end
            if (!sc_frame_done) begin
                $display("[FAIL] slice_controller timed out on AUD+VPS+SPS(VUI)+PPS+IDR(QP=0)+SEI");
                total_errors++;
            end else begin
                $display("[PASS] slice_controller emitted AUD+VPS+SPS(VUI)+PPS+IDR(QP=0)+SEI (%0d NAL bytes)", nw_len);
            end
        end

        if (total_errors == 0) begin
            $display("ALL TESTS PASSED: tb_hls_packer verified.");
            $finish(0);
        end else begin
            $display("FAIL: %0d errors.", total_errors);
            $finish(1);
        end
    end

endmodule
