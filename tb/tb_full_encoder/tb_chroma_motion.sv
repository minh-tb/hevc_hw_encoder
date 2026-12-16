module tb_chroma_motion;
    reg clk=0,rst_n=0;
    always #5 clk=!clk;
    hevc_encoder_top #(.EXTENDED_PROFILE_EN(1),.FRAME_WIDTH(1920),.FRAME_HEIGHT(1080)) dut(
        .clk(clk),.rst_n(rst_n),.encode_start(1'b0),.cfg_format(8'd5),.in_valid(1'b0));
    integer f,m,x8,y8,x0,y0,exp_x,exp_y;
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1;
        force dut.reg_tu_comp=2;
        force dut.latched_cu_ctu_x=20;
        force dut.latched_cu_ctu_y=10;
        force dut.mc_sub_off_x=1;
        force dut.mc_sub_off_y=2;
        for (f=1;f<=3;f=f+1) begin
            force dut.active_format=f;
            x0=(f==3)?40:20;
            y0=(f>=2)?48:24;
            force dut.reg_tu_x=x0;
            force dut.reg_tu_y=y0;
            for (m=-2048;m<=2047;m=m+1) begin
                force dut.mc_active_mv_x=m;
                force dut.mc_active_mv_y= -1-m;
                #1;
                x8=m*(f==3 ? 2 : 1);
                y8=(-1-m)*(f>=2 ? 2 : 1);
                exp_x=20*(f==3?64:32)+x0+1+(x8>>>3);
                exp_y=10*(f>=2?64:32)+y0+2+(y8>>>3);
                if ($signed(dut.mc_base_x)!==exp_x || $signed(dut.mc_base_y)!==exp_y ||
                    dut.mc_frac_x!==x8[2:0] || dut.mc_frac_y!==y8[2:0])
                    $fatal(1,"Chroma motion format %d mv %d expected (%d,%d) got (%d,%d)",
                           f,m,exp_x,exp_y,dut.mc_base_x,dut.mc_base_y);
            end
        end
        $display("PASS 12288 signed chroma MV pairs, 422 half horizontal and 444 even phases");
        $finish;
    end
endmodule
