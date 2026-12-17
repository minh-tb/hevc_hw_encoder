`timescale 1ns/1ps
// A valid first extension sample does not make the entire 2N edge valid.
module tb_intra_reference_tail #(parameter EXTENDED = 1);
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;
    hevc_encoder_top #(.EXTENDED_PROFILE_EN(EXTENDED)) dut (
        .clk(clk), .rst_n(rst_n), .encode_start(1'b0), .total_frames(16'd1),
        .cfg_format(8'd5), .in_valid(1'b0)
    );
    integer fmt, plane, dim, axis, i, n, factor, expected, last_sample, checks = 0;
    reg [11:0] width, height;
    reg [7:0] format_byte, index;
    reg [5:0] x, y;
    reg [2:0] lg;
    reg [1:0] comp;
    initial begin
        repeat (2) @(negedge clk);
        rst_n = 1;
        force dut.ctu_frame_start = 0;
        force dut.latched_cu_ctu_x = 1;
        force dut.latched_cu_ctu_y = 16;
        force dut.top_blocked = 1;
        force dut.xheads = 1;
        force dut.active_format = format_byte;
        force dut.active_w = width;
        force dut.active_h = height;
        force dut.tu_valid = 1;
        force dut.tu_ready_signal = 1;
        force dut.tu_comp = comp;
        force dut.tu_size_log2 = lg;
        force dut.tu_x = x;
        force dut.tu_y = y;
        force dut.reg_tu_x = x;
        force dut.reg_tu_y = y;
        force dut.reg_tu_size_log2 = lg;
        force dut.intra_ref_idx = index;
        force dut.intra_ref_active_q = 0;
        force dut.rmd_latched_ctu_x = 1;
        force dut.rmd_latched_ctu_y = 16;
        force dut.rmd_eff_pu_x = x;
        force dut.rmd_eff_pu_y = y;
        force dut.rmd_eff_size_log2 = 5;
        force dut.rmd_ref_idx = index;
        for (fmt=1; fmt<=(EXTENDED ? 3 : 1); fmt=fmt+1)
        for (plane=0; plane<3; plane=plane+1)
        for (axis=0; axis<2; axis=axis+1)
        for (dim=32; dim<=64; dim=dim+8) begin
            // axis 0 reads the left column, axis 1 reads the top row.
            width = 64 + (axis ? dim : 64);
            height = 1024 + (axis ? 64 : dim);
            format_byte = (EXTENDED ? 8 : 4) + fmt;
            comp = plane;
            factor = plane && (axis ? fmt!=3 : fmt==1) ? 2 : 1;
            lg = factor==1 ? 5 : 4;
            n = 1 << lg;
            last_sample = dim/factor - 1;
            // Change the request between cases so the availability functions
            // are sampled afresh even when the TU size is unchanged.
            y = 4;
            x = 4;
            #1;
            y = 0;
            x = 0;
            @(posedge clk);
            @(negedge clk);
            for (i=0; i<2*n; i=i+1) begin
                index = (axis ? 0 : 2*n) + i + 1;
                #1;
                expected = i < last_sample ? i : last_sample;
                if ((axis ? dut.top_col_clamped : dut.left_row_clamped) !== expected)
                    $fatal(1,"Tail fmt=%0d plane=%0d axis=%0d extent=%0d ref=%0d expected=%0d got=%0d",
                           fmt,plane,axis,dim,i,expected,axis ? dut.top_col_clamped : dut.left_row_clamped);
                if (!plane && (axis ? dut.rmd_top_col_clamped : dut.rmd_left_row_clamped) !== expected)
                    $fatal(1,"RMD tail axis=%0d extent=%0d ref=%0d",axis,dim,i);
                checks = checks + 1;
            end
        end
        // Full interior CTU and a blocked left edge must not inherit the tail.
        comp = 0; lg = 5; width = 1920; height = 1080;
        force dut.latched_cu_ctu_y = 15;
        index = 128;
        @(negedge clk);
        if (dut.left_row_clamped !== 63) $fatal(1,"Interior CTU clipped");
        force dut.xheads = 3;
        y = 4; #1; y = 0;
        @(negedge clk);
        if (dut.left_row_clamped !== 31) $fatal(1,"Unavailable extension crossed boundary");
        $display("PASS %0d partial and aligned reference taps, interior and blocked edges",checks);
        $finish;
    end
endmodule
