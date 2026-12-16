`timescale 1ns/1ps
module tb_ccp_syntax;
    reg clk=0,rst_n=0,req=0,bypass,ts,intra,enabled;
    reg [1:0] mode,comp;
    reg [2:0] size;
    wire done,valid,ep,bin;
    wire [7:0] id;
    integer cycle=0, stalls=0;
    reg [3:0] alpha;
    reg cbf;
    wire ready=cycle%5>=2;
    always #5 clk=~clk;
    always @(posedge clk) cycle<=cycle+1;
    syntax_coeff dut (
        .clk(clk), .rst_n(rst_n), .coeff_valid(req), .cu_valid(req), .cu_depth(2'd2),
        .coeff_done(done), .comp_id(comp), .is_intra(intra), .is_merge(1'b0),
        .tu_size_log2(size), .tu_cbf(cbf), .ccp_present(1'b1), .ccp_alpha(alpha), .last_sig_pos(10'd15),
        .scan_mode(2'd0), .tu_cg_mask_en(1'b0), .real_cbf_en(1'b1),
        .cu_cbf_cb(1'b1), .cu_cbf_cr(1'b1), .sdh_en(1'b1),
        .ts_en(1'b1), .tu_ts_flag(ts), .dqp_en(1'b0), .cu_code_dqp(1'b0),
        .rdpcm_enabled(enabled), .tq_bypass(bypass), .rdpcm_mode(mode),
        .rqt_mode_en(1'b1), .rqt_infer_cbf_luma(1'b1), .rqt_valid_cbf(1'b1),
        .rqt_emit_root_only(1'b0), .rqt_header_only(1'b0), .rqt_emit_split(1'b0),
        .rqt_emit_cbf_cb(1'b0), .rqt_emit_cbf_cr(1'b0), .rqt_tr_depth(2'd0),
        .coeff_rd_data(16'sd1), .bin_valid(valid), .bin_rdy(ready),
        .bin_ctx_id(id), .bin_is_ep(ep), .bin_value(bin));

    reg [9:0] expected[0:7], held;
    reg blocked=0;
    integer prefix, seen, cases=0, c, m, v, z, k, base;
    always @(posedge clk) begin
        if (blocked && (!valid || {ep,id,bin} !== held)) $fatal(1,"unstable bin under stall");
        held={ep,id,bin};
        blocked=valid && !ready;
        if (blocked) stalls=stalls+1;
        if (valid && ready) begin
            if (seen<prefix) begin
                if ({ep,id,bin} !== expected[seen])
                    $fatal(1,"prefix %0d got %h expected %h",seen,{ep,id,bin},expected[seen]);
            end else if (!ep && id>=183) $fatal(1,"unexpected context %0d",id);
            seen=seen+1;
        end
    end
    initial begin
        size=2; bypass=0; ts=1; enabled=1; mode=2;
        repeat(3) @(negedge clk); rst_n=1;
        for(c=1;c<=2;c=c+1) for(m=0;m<9;m=m+1)
        for(v=0;v<2;v=v+1) for(z=0;z<2;z=z+1) begin
            @(negedge clk);
            comp=c; intra=v; cbf=z; alpha=m<5 ? m : m+4;
            seen=0; prefix=0; base=c==1 ? 190 : 195;
            for(k=0;k<4 && k<=alpha[2:0];k=k+1) begin
                expected[prefix]=2*(base+k)+(k<alpha[2:0]);
                prefix=prefix+1;
            end
            if(m!=0) begin
                expected[prefix]=2*(base+4)+alpha[3];
                prefix=prefix+1;
            end
            if(cbf) begin
                expected[prefix]={1'b0,8'd184,1'b1};
                prefix=prefix+1;
                if(!intra) begin
                    expected[prefix]={1'b0,8'd187,1'b1};
                    expected[prefix+1]={1'b0,8'd189,1'b1};
                    prefix=prefix+2;
                end
            end
            req=1; @(negedge clk); req=0;
            alpha='x; cbf='x;
            while(!done) @(negedge clk);
            if(z ? seen<=prefix : seen!=prefix) $fatal(1,"CBF=%0d prefix=%0d bins=%0d",z,prefix,seen);
            cases=cases+1;
        end
        $display("PASS %0d CCP syntax cases Cb/Cr, zero and nonzero CBF, TS and RDPCM, %0d stalls",cases,stalls);
        $finish;
    end
    initial #300000 $fatal(1,"timeout");
endmodule
