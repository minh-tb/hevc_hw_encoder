`timescale 1ns/1ps
module tb_rdpcm_syntax;
    reg clk=0,rst_n=0,req=0,bypass,ts,intra,enabled;
    reg [1:0] mode,comp;
    reg [2:0] size;
    wire done,valid,ep,bin;
    wire [7:0] id;
    integer cycle=0, n, flags, dirs, signs, stalls=0;
    wire ready=cycle%5>=2;
    always #5 clk=~clk;
    always @(posedge clk) cycle<=cycle+1;
    syntax_coeff dut (
        .clk(clk), .rst_n(rst_n), .coeff_valid(req), .cu_valid(req), .cu_depth(2'd2),
        .coeff_done(done), .comp_id(comp), .is_intra(intra), .is_merge(1'b0),
        .tu_size_log2(size), .tu_cbf(1'b1), .last_sig_pos(10'd15),
        .scan_mode(2'd0), .tu_cg_mask_en(1'b0), .real_cbf_en(1'b1),
        .cu_cbf_cb(1'b1), .cu_cbf_cr(1'b1), .sdh_en(1'b1),
        .ts_en(1'b1), .tu_ts_flag(ts), .dqp_en(1'b0), .cu_code_dqp(1'b0),
        .rdpcm_enabled(enabled), .tq_bypass(bypass), .rdpcm_mode(mode),
        .rqt_mode_en(1'b1), .rqt_infer_cbf_luma(1'b1), .rqt_valid_cbf(1'b1),
        .rqt_emit_root_only(1'b0), .rqt_header_only(1'b0), .rqt_emit_split(1'b0),
        .rqt_emit_cbf_cb(1'b0), .rqt_emit_cbf_cr(1'b0), .rqt_tr_depth(2'd0),
        .coeff_rd_data(16'sd1), .bin_valid(valid), .bin_rdy(ready),
        .bin_ctx_id(id), .bin_is_ep(ep), .bin_value(bin));

    reg [9:0] expected[0:2], held;
    reg blocked=0;
    integer prefix, seen, cases=0, c, m, v, z;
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
            if (ep && dut.state == dut.S_SIGN_SCAN) signs=signs+1;
            if (!ep && (id==186 || id==187)) flags=flags+1;
            if (!ep && (id==188 || id==189)) dirs=dirs+1;
            seen=seen+1;
        end
    end

    task automatic check_tu;
        begin
            @(negedge clk); seen=0; prefix=0; signs=0;
            if(!bypass && size==2) begin
                expected[prefix]={1'b0,comp==0 ? 8'd183 : 8'd184,ts};
                prefix=prefix+1;
            end
            if(!intra && enabled && (ts || bypass)) begin
                expected[prefix]={1'b0,comp==0 ? 8'd186 : 8'd187,|mode};
                prefix=prefix+1;
                if(mode!=0) begin
                    expected[prefix]={1'b0,comp==0 ? 8'd188 : 8'd189,mode[1]};
                    prefix=prefix+1;
                end
            end
            req=1; @(negedge clk); req=0;
            while(!done) @(negedge clk);
            if(seen<=prefix || signs != ((bypass || (enabled && ts && mode!=0)) ? 16:15))
                $fatal(1,"prefix/signs %0d/%0d comp=%0d mode=%0d bypass=%0d ts=%0d",seen,signs,comp,mode,bypass,ts);
            cases=cases+1;
        end
    endtask
    initial begin
        flags=0; dirs=0;
        repeat(3) @(negedge clk); rst_n=1;
        for(c=0;c<3;c=c+1) for(v=0;v<2;v=v+1) begin
            comp=c; intra=v; enabled=1;
            for(m=0;m<3;m=m+1) begin
                mode=m; bypass=1; ts=0;
                for(z=2;z<=5;z=z+1) begin size=z; check_tu(); end
                size=2; bypass=0; ts=1; check_tu();
            end
            mode=0; ts=0; check_tu();
            enabled=0; bypass=1; check_tu();
        end
        if(flags!=45 || dirs!=30 || !stalls) $fatal(1,"coverage %0d/%0d",flags,dirs);
        $display("PASS %0d RDPCM syntax cases %0d flags %0d directions %0d stalls",cases,flags,dirs,stalls);
        $finish;
    end
    initial #5000000 $fatal(1,"timeout");
endmodule
