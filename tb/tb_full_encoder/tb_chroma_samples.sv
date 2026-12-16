`timescale 1ns/1ps
module tb_chroma_samples;
    reg clk=0,rst_n=0;
    always #5 clk=!clk;
    hevc_encoder_top #(.EXTENDED_PROFILE_EN(1),.FRAME_WIDTH(192),.FRAME_HEIGHT(128)) dut(
        .clk(clk),.rst_n(rst_n),.encode_start(1'b0),.cfg_format(8'd5),.in_valid(1'b0));
    integer f,i,j,k,sx,sy,tw,th,writes=0,reads=0,lines=0;
    integer addr,pixel;
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        force dut.orig_wr_bank=1;
        force dut.orig_rd_bank=1;
        force dut.orig_ctus_loaded=1;
        force dut.seed_ctu_ram=0;
        force dut.core_in_ready=1;
        force dut.pcm_recon=0;
        force dut.recon_out_valid=0;
        force dut.recon_out_comp=1;
        force dut.active_inloop_ctu_x=2;
        for(f=1;f<=3;f=f+1) begin
            force dut.active_format=f;
            sx=f==3 ? 1:2;
            sy=f==1 ? 2:1;
            tw=64/sx;
            th=64/sy;
            force dut.core_in_valid=1;
            for(k=0;k<4096;k=k+1) begin
                pixel=((k/64)/sy)*64+(k%64)/sx;
                force dut.orig_write_ptr=k;
                force dut.core_in_pixel_u=pixel;
                force dut.core_in_pixel_v=4095-pixel;
                @(negedge clk);
                writes=writes+1;
            end
            force dut.core_in_valid=0;
            for(j=0;j<th;j=j+1) for(i=0;i<tw;i=i+1) begin
                force dut.orig_res_rd_x=i;
                force dut.orig_res_rd_y=j;
                @(negedge clk);
                pixel=j*64+i;
                if(dut.orig_u_data_q!==pixel || dut.orig_v_data_q!==4095-pixel)
                    $fatal(1,"original format=%d x=%d y=%d got U=%d V=%d",f,i,j,dut.orig_u_data_q,dut.orig_v_data_q);
                reads=reads+1;
            end
            force dut.recon_out_valid=1;
            for(j=0;j<th;j=j+1) for(i=0;i<tw;i=i+1) begin
                force dut.recon_out_x=i;
                force dut.recon_out_y=j;
                pixel=j*64+i;
                force dut.recon_out_pixel=pixel;
                @(negedge clk);
                if(dut.lb_u_we!==(j==th-1) || dut.corner_u_we!==(j==th-1 && i==tw-1) ||
                   dut.lb_c_wa!==2*tw+i) $fatal(1,"border format=%d x=%d y=%d",f,i,j);
                if(j==th-1) lines=lines+1;
            end
            force dut.recon_out_valid=0;
            force dut.intra_ref_s1_comp=1;
            for(j=0;j<th;j=j+1) for(i=0;i<tw;i=i+1) begin
                force dut.ref_calc_row=j;
                force dut.ref_calc_col=i;
                force dut.is_luma_comp=0;
                #1;
                addr=dut.recon_rd_addr;
                force dut.intra_ref_s1_recon_addr=addr;
                @(negedge clk);
                if(dut.intra_u_q!==j*64+i) $fatal(1,"local format=%d x=%d y=%d",f,i,j);
            end
        end
        $display("PASS %0d beats, %0d original pairs and local samples, %0d line writes",writes,reads,lines);
        $finish;
    end
    initial #500000 $fatal(1,"timeout");
endmodule
