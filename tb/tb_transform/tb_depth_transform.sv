`timescale 1ns/1ps
module tb_depth_transform;
    reg clk=0, rst_n=0, valid=0, fwd=0, skip=0, bypass=0;
    always #5 clk=~clk;
    reg [1:0] depth;
    reg [2:0] log2n;
    reg [16383:0] block;
    wire [16383:0] result;
    wire ready, done, st_ready, st_done;
    wire [9:0] a0,a1;
    reg [9:0] r0,r1;
    reg signed [15:0] in0,in1;
    wire signed [15:0] out0,out1;
    dct_top full(.clk(clk),.rst_n(rst_n),.depth_code(depth),
        .fwd_inv_n(fwd),.tu_size_log2(log2n),.is_dst7(1'b0),.is_ts(skip),.tq_bypass(bypass),
        .in_valid(valid),.in_ready(ready),.in_data(block),.out_ready(1'b1),
        .out_valid(done),.out_data(result));
    reg st_valid=0;
    dct_top #(.STREAM_IO(1)) stream(.clk(clk),.rst_n(rst_n),.depth_code(depth),
        .fwd_inv_n(fwd),.tu_size_log2(log2n),.is_dst7(1'b0),.is_ts(skip),.tq_bypass(bypass),
        .in_valid(st_valid),.in_ready(st_ready),.in_data(16384'd0),.out_ready(1'b1),
        .out_valid(st_done),.stream_in_addr0(a0),.stream_in_addr1(a1),
        .stream_in_data0(in0),.stream_in_data1(in1),
        .stream_out_rd_en0(1'b1),.stream_out_rd_en1(1'b1),
        .stream_out_rd_addr0(r0),.stream_out_rd_addr1(r1),
        .stream_out_rd_data0(out0),.stream_out_rd_data1(out1));
    always @(posedge clk) begin
        in0<=block[16*a0+:16];
        in1<=block[16*a1+:16];
    end
    integer d,n,x,y,dir,k,t,shift,val,expectation,ts_cases=0,dc_cases=0;
    function automatic integer scale_skip(input integer v);
        if(bypass) scale_skip=v;
        else if(fwd) scale_skip=v*(1<<shift);
        else scale_skip=(v+(1<<(shift-1))) >>> shift;
    endfunction
    task automatic launch;
        begin
            @(negedge clk);
            if(!ready) $fatal(1,"DCT busy");
            valid=1;
            @(negedge clk); valid=0;
            while(!done) @(negedge clk);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        for(d=0;d<=2;d=d+1) begin
            depth=d;
            shift=5-2*d;
            log2n=2;
            for(t=0;t<4;t=t+1) begin
                fwd=t[0]; bypass=t[1]; skip=!bypass;
                block=0;
                for(k=0;k<16;k=k+1) begin
                    val=(k-8)*((1<<(8+2*d))-1)/8;
                    block[(k/4*32+k%4)*16+:16]=val;
                end
                launch();
                @(negedge clk);
                if(!st_ready) $fatal(1,"Streaming DCT busy");
                st_valid=1; @(negedge clk); st_valid=0;
                while(!st_done) @(negedge clk);
                for(k=0;k<16;k=k+2) begin
                    r0=k/4*32+k%4; r1=r0+1;
                    @(negedge clk);
                    expectation=scale_skip($signed(block[16*r0+:16]));
                    if($signed(result[16*r0+:16])!==expectation || out0!==expectation)
                        $fatal(1,"depth=%d mode=%d p=%d expected=%d actual=%d stream=%d",d,t,r0,expectation,$signed(result[16*r0+:16]),out0);
                    expectation=scale_skip($signed(block[16*r1+:16]));
                    if($signed(result[16*r1+:16])!==expectation || out1!==expectation)
                        $fatal(1,"Second lane depth=%d mode=%d p=%d",d,t,r1);
                    ts_cases=ts_cases+2;
                end
            end
            skip=0; bypass=0;
            for(n=2;n<=5;n=n+1) begin
                log2n=n;
                block=0;
                val=(1<<(8+2*d))-1;
                for(y=0;y<(1<<n);y=y+1)
                for(x=0;x<(1<<n);x=x+1) block[16*(32*y+x)+:16]=val;
                fwd=1;
                launch();
                expectation=val*(1<<(7-2*d));
                if($signed(result[15:0])!==expectation)
                    $fatal(1,"DC depth=%d log2n=%d expected=%d got=%d",d,n,expectation,$signed(result[15:0]));
                block=0;
                block[15:0]=expectation;
                fwd=0;
                launch();
                for(y=0;y<(1<<n);y=y+1)
                for(x=0;x<(1<<n);x=x+1) begin
                    if($signed(result[16*(32*y+x)+:16])!==val) $fatal(1,"inverse DC depth=%d n=%d x=%d y=%d",d,n,x,y);
                    dc_cases=dc_cases+1;
                end
            end
        end
        $display("PASS %0d TS/bypass samples on both interfaces, %0d IDCT samples",ts_cases,dc_cases);
        $finish;
    end
    initial #2000000 $fatal(1,"Timeout");
endmodule
