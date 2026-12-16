// Exercise real syntax_coeff with four 32x32 Y and eight 16x16 (4:2:0) or 32x32 (4:4:4) chroma TUs.
// This is a transport capacity test. The raw profile bound is a separate check.
module tb_phase6_dense #(parameter FULL_CHROMA=0);
    localparam W=FULL_CHROMA ? 12 : 10;
    localparam LEVEL=FULL_CHROMA ? 4095 : 1023;
    localparam READS=FULL_CHROMA ? 12288 : 6144;
    reg clk=0,rst_n=0,req=0,seal=0,drain=0,ready=0;
    reg [1:0] comp=0;
    wire valid,ep,value,in_ready,done,coeff_done,overflow,out_valid;
    wire [7:0] ctx;
    wire [1:0] tag_out;
    wire [W-1:0] data_out;
    wire [11:0] addr;
    wire rd;
    reg signed [15:0] level;
    reg [9:0] expected[0:491519];
    integer n=0,r=0,tu,reads=0,words;
    always #1 clk=~clk;
    always @(posedge clk) begin
        if(rd) begin
            level<=addr[0] ? -LEVEL : LEVEL;
            reads<=reads+1;
        end
        if(valid && in_ready) begin
            if (n>=491520) $fatal(1,"Scoreboard overflow");
            expected[n]={ep,value,ctx};
            n=n+1;
        end
        if(out_valid && ready) begin
            if (tag_out!={1'b0,expected[r][9]} ||
                (tag_out==1 ? data_out[0]!==expected[r][8] : data_out[8:0]!==expected[r][8:0]))
                $fatal(1,"bin mismatch %0d",r);
            r=r+1;
        end
    end
    syntax_coeff sc(
        .clk(clk),.rst_n(rst_n),.coeff_valid(req),.cu_valid(req && comp==0),
        .cu_depth(2'd1),.comp_id(comp),.is_intra(1'b1),.is_merge(1'b0),
        .tu_size_log2(FULL_CHROMA || comp==0?3'd5:3'd4),.tu_cbf(1'b1),
        .last_sig_pos(FULL_CHROMA || comp==0?10'd1023:10'd255),.scan_mode(2'b0),
        .tu_cg_mask_en(1'b1),.tu_cg_nonzero_mask(~64'd0),
        .real_cbf_en(1'b1),.cu_cbf_cb(1'b1),.cu_cbf_cr(1'b1),
        .sdh_en(1'b0),.ts_en(1'b0),.tu_ts_flag(1'b0),
        .dqp_en(1'b0),.cu_code_dqp(1'b0),.cu_dqp_val(7'd0),
        .rqt_mode_en(1'b0),.coeff_rd_en(rd),.coeff_rd_addr(addr),
        .coeff_rd_data(level),.bin_valid(valid),.bin_value(value),
        .bin_ctx_id(ctx),.bin_is_ep(ep),.bin_rdy(in_ready),.coeff_done(coeff_done));
    cabac_record_buffer #(.PIXEL_WIDTH(W)) dut(.clk(clk),.rst_n(rst_n),.clear(1'b0),.seal(seal),
        .retire(1'b0),.drain(drain),.valid(valid),.ready(ready),
        .tag_in({1'b0,ep}),.data_in(ep ? {{(W-1){1'b0}},value} : {{(W-9){1'b0}},value,ctx}),
        .in_ready(in_ready),.out_valid(out_valid),.done(done),
        .tag_out(tag_out),.data_out(data_out),.overflow(overflow));
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(tu=0;tu<12;tu=tu+1) begin
            @(negedge clk); comp=tu%3; req=1;
            @(negedge clk); req=0;
            while(!coeff_done) @(negedge clk);
        end
        seal=1;
        @(negedge clk); seal=0; drain=1;
        words=dut.length[0];
        while(!done) begin
            ready=$urandom%5!=0;
            @(negedge clk);
        end
        if(n<=65535 || n!=r || reads!=READS || overflow) $fatal(1,"bins=%0d reads=%0d replay=%0d",n,reads,r);
        $display("PASS syntax_coeff %0d levels, %0d bins into %0d records",reads,n,words);
        $finish;
    end
    initial #6000000 $fatal(1,"timeout");
endmodule
