`timescale 1ns/1ps
// Isolate the coding-tree schedulers from transform and entropy latencies.
module tb_chroma_schedule;
    reg clk=0, rst_n=0;
    always #5 clk=!clk;
    hevc_encoder_top #(.EXTENDED_PROFILE_EN(1),.FRAME_WIDTH(64),.FRAME_HEIGHT(64)) dut(
        .clk(clk),.rst_n(rst_n),.encode_start(1'b0),.cfg_format(8'd5),.in_valid(1'b0));
    integer f,path,idx,per_q,comp,l2,px,py,half_idx,q,total,step;
    integer requests=0,lowers=0;
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        force dut.ctu_frame_start=0;
        force dut.trigger_leaf_cu=0;
        force dut.rqt_cu_fin_push=0;
        force dut.tu_ready_signal=1;
        force dut.recon_out_valid=0;
        force dut.recon_out_last=1;

        for (f=0;f<=3;f=f+1) begin
            force dut.active_format=f;
            for(path=0;path<(f==0 ? 3:4);path=path+1) begin
                @(negedge clk);
                dut.rqt_state=path==0 ? dut.RQT_FAST_LAUNCH :
                              path==3 ? dut.RQT_CHROMA_LAUNCH : dut.RQT_SKIP_LAUNCH;
                dut.rqt_cu_l2=path>=2 ? 6 : 5;
                dut.rqt_cu_size=path>=2 ? 64 : 32;
                dut.rqt_cu_x=path>=2 ? 0 : 32;
                dut.rqt_cu_y=path>=2 ? 0 : 32;
                dut.rqt_skip64_q=0;
                dut.rqt_sub_step=0;
                dut.rqt_chroma_comp=1;
                dut.rqt_walk_idx=0;
                dut.rqt_split_mask=path>=2 ? 1 : 0;
                dut.tu_valid=0;
                per_q=(f==0 ? 1 : f==2 ? 5 : 3)-(path==3);
                total=per_q*(path>=2 ? 4:1);
                for (idx=0;idx<total;idx=idx+1) begin
                    step=idx%per_q+(path==3);
                    q=path>=2 ? idx/per_q : 3;
                    comp=(f==2 ? (step+1)/2 : step);
                    half_idx=(f==2 && step!=0 && step%2==0);
                    px=(q%2)*32;
                    py=(q/2)*32+half_idx*16;
                    l2=(comp==0 || f==3) ? 5:4;
                    if (comp!=0 && f!=3) px=px/2;
                    if (comp!=0 && f==1) py=py/2;
                    @(negedge clk);
                    if (dut.tu_valid!==1 || dut.tu_x!==px || dut.tu_y!==py ||
                        dut.tu_size_log2!==l2 || dut.tu_comp!==comp ||
                        dut.tu_is_last_in_cu!==(idx==total-1))
                        $fatal(1,"format=%d path=%d step=%d got comp=%d xy=%d,%d size=%d last=%b",
                               f,path,idx,dut.tu_comp,dut.tu_x,dut.tu_y,dut.tu_size_log2,dut.tu_is_last_in_cu);
                    @(negedge clk);
                    force dut.recon_out_valid=1;
                    #1;
                    if ((path==1 || path==2) && dut.rqt_cu_done_pulse!==(idx==total-1))
                        $fatal(1,"skip done");
                    @(negedge clk);
                    force dut.recon_out_valid=0;
                    requests=requests+1;
                    lowers=lowers+half_idx;
                end
            end
        end
        if(!lowers) $fatal(1,"missing lower half");
        $display("PASS %0d requests, %0d second halves including 64x64 skip and split trees",requests,lowers);
        $finish;
    end
endmodule
