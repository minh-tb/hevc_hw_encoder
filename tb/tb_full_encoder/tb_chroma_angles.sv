`timescale 1ns/1ps
module tb_chroma_angles;
    reg clk=0,rst_n=0;
    always #5 clk=!clk;
    hevc_encoder_top #(.EXTENDED_PROFILE_EN(1),.FRAME_WIDTH(64),.FRAME_HEIGHT(64)) dut(
        .clk(clk),.rst_n(rst_n),.encode_start(1'b0),.cfg_format(8'd5),.in_valid(1'b0));
    integer f,i,k,l2,ang,scan,count=0;
    reg [5:0] dir422[0:34];
    reg [5:0] px,py;
    initial begin
        {dir422[0],dir422[1],dir422[2],dir422[3],dir422[4],dir422[5],dir422[6],
         dir422[7],dir422[8],dir422[9],dir422[10],dir422[11],dir422[12],dir422[13],
         dir422[14],dir422[15],dir422[16],dir422[17],dir422[18],dir422[19],dir422[20],
         dir422[21],dir422[22],dir422[23],dir422[24],dir422[25],dir422[26],dir422[27],
         dir422[28],dir422[29],dir422[30],dir422[31],dir422[32],dir422[33],dir422[34]} =
        {6'd0,6'd1,6'd2,6'd2,6'd2,6'd2,6'd3,6'd5,6'd7,6'd8,6'd10,6'd12,6'd13,6'd15,
         6'd17,6'd18,6'd19,6'd20,6'd21,6'd22,6'd23,6'd23,6'd24,6'd24,6'd25,6'd25,6'd26,
         6'd27,6'd27,6'd28,6'd28,6'd29,6'd29,6'd30,6'd31};
        repeat(2) @(negedge clk);
        rst_n=1;
        force dut.latched_cu_is_intra=1;
        force dut.latched_cu_is_nxn=0;
        force dut.reg_tu_comp=1;
        force dut.tq_tu_comp=1;
        for(f=1;f<=3;f=f+1) for(i=0;i<=34;i=i+1) for(l2=2;l2<=5;l2=l2+1) begin
            force dut.active_format=f;
            force dut.latched_cu_chroma_dir=i;
            force dut.dct_out_tu_size_log2=l2;
            ang=f==2 ? dir422[i] : i;
            scan=ang>=6 && ang<=14 ? 2 : ang>=22 && ang<=30 ? 1 : 0;
            if(l2>(f==3 ? 3:2)) scan=0;
            #1;
            if (dut.active_tu_intra_mode!==ang || dut.mdcs_pred_mode_intra!==ang || dut.scan_mode!==scan)
                $fatal(1,"fmt=%0d mode=%0d l2=%0d got %0d scan=%0d",f,i,l2,dut.active_tu_intra_mode,dut.scan_mode);
            count=count+1;
        end
        force dut.active_format=3;
        force dut.latched_cu_is_nxn=1;
        force dut.latched_cu_intra_modes_nxn={6'd3,6'd2,6'd1,6'd0};
        for(k=0;k<4;k=k+1) begin
            px=k[0]*4; py=k[1]*4;
            force dut.reg_tu_x=px;
            force dut.reg_tu_y=py;
            force dut.tq_tu_x=px;
            force dut.tq_tu_y=py;
            #1;
            if(dut.active_tu_intra_mode!==k || dut.mdcs_pred_mode_intra!==k)
                $fatal(1,"NxN 444 DM quadrant %0d",k);
        end
        $display("PASS %0d chroma angle and scan combinations plus 4 NxN derived modes",count);
        $finish;
    end
endmodule
