module tb_chroma_cbf;
    reg clk=0, rst_n=0, req=0, ready=0;
    reg [1:0] tr_depth;
    reg [3:0] flags;
    reg [1:0] emit_plane;
    reg dual;
    wire valid, value, done, ep;
    wire [7:0] ctx;
    always #1 clk=!clk;
    syntax_coeff dut(
        .clk(clk), .rst_n(rst_n), .coeff_valid(req), .cu_valid(1'b0),
        .comp_id(2'd0), .tu_size_log2(3'd3), .is_intra(1'b1), .tu_cbf(1'b0),
        .rqt_dual_chroma(dual), .cu_cbf_cb_bottom(flags[1]), .cu_cbf_cr_bottom(flags[3]),
        .cu_cbf_cb(flags[0]), .cu_cbf_cr(flags[2]),
        .rqt_mode_en(1'b1), .rqt_header_only(1'b1), .rqt_emit_split(1'b0),
        .rqt_emit_cbf_cb(emit_plane[0]), .rqt_emit_cbf_cr(emit_plane[1]),
        .rqt_tr_depth(tr_depth), .rqt_split_val(1'b1),
        .bin_valid(valid), .bin_value(value), .bin_is_ep(ep), .bin_ctx_id(ctx),
        .coeff_done(done), .bin_rdy(ready));
    integer i, j, k, n, count, cases=0, stalls=0;
    reg [3:0] expected;
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(i=0;i<3;i=i+1) for(j=0;j<16;j=j+1)
        for(k=1;k<4;k=k+1) for(n=0;n<2;n=n+1) begin
            tr_depth=i; flags=j; emit_plane=k; dual=n;
            expected=k==2 ? (j>>2) : (dual ? j : {2'b0,flags[2],flags[0]});
            req=1; ready=0; @(negedge clk); req=0;
            count=0;
            while(!done) begin
                ready=($urandom%3)!=0;
                if(valid) begin
                    if (ep!==0 || ctx!==33+i || value!==expected[count])
                        $fatal(1,"depth=%d cbf=%b emit=%b dual=%d bin=%d",i,flags,k,n,count);
                    if (ready) count=count+1;
                    else stalls=stalls+1;
                end
                @(negedge clk);
            end
            if (count!==(k==3?2:1)*(n+1))
                $fatal(1,"Wrong CBF count, emit=%b dual=%d sent=%d",k,n,count);
            cases=cases+1;
        end
        if(!stalls) $fatal(1,"No backpressure");
        $display("PASS Cb0 Cb1 Cr0 Cr1 order and depth contexts, %0d cases %0d stalls",cases,stalls);
        $finish;
    end
    initial #200000 $fatal(1,"timeout");
endmodule
