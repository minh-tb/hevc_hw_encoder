`timescale 1ns/1ps
module tb_rdpcm_dct;
    reg clk=0, rst_n=0, forward, req=0, ready=0, rd=0, bypass;
    reg [2:0] size;
    reg [1:0] mode, depth;
    wire [9:0] addr0,addr1;
    reg [9:0] index;
    reg signed [15:0] a,b;
    wire signed [15:0] p,q;
    wire go, done;
    reg signed [15:0] src[0:1023], expected[0:1023];
    always #5 clk=~clk;
    always @(posedge clk) begin a<=src[addr0]; b<=src[addr1]; end
    dct_top #(.STREAM_IO(1)) dut(
        .clk(clk), .rst_n(rst_n), .depth_code(depth), .fwd_inv_n(forward),
        .tu_size_log2(size), .is_dst7(1'b0), .is_ts(!bypass), .tq_bypass(bypass), .rdpcm_mode(mode),
        .in_valid(req), .in_ready(go), .out_valid(done), .out_ready(ready),
        .stream_in_addr0(addr0), .stream_in_addr1(addr1),
        .stream_in_data0(a), .stream_in_data1(b),
        .stream_out_rd_en0(rd), .stream_out_rd_en1(rd),
        .stream_out_rd_addr0(index), .stream_out_rd_addr1(index+10'd1),
        .stream_out_rd_data0(p), .stream_out_rd_data1(q));
    integer n,x,y,i,k,v,z,f,j,r,t,delta,prior,hits=0;
    function automatic integer value(input integer xx,yy);
        value = ((xx*179+yy*213+7)%473)-236;
    endfunction
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(z=2;z<=5;z=z+1) for(v=0;v<=2;v=v+1) for(f=0;f<=4;f=f+1) if(f<2 || z==2) begin
            size=z; n=1<<z; mode=v; forward=(f==1); bypass=f<2; depth=f<2 ? 2 : f-2;
            for(y=0;y<n;y=y+1) for(x=0;x<n;x=x+1) begin
                i=y*32+x;
                prior = (v==2 && y>0) ? value(x,y-1) : (v==1 && x>0) ? value(x-1,y) : 0;
                delta=value(x,y)-prior;
                src[i]=forward ? value(x,y) : bypass ? delta : delta<<<(5-2*depth);
                expected[i]=forward ? delta : value(x,y);
            end
            @(negedge clk); while(!go) @(negedge clk);
            req=1; @(negedge clk); req=0; mode=0;
            while(!done) @(negedge clk);
            repeat(4) @(negedge clk);
            if(!done) $fatal(1,"lost output");
            ready=1; @(negedge clk); ready=0; rd=1;
            for(y=0;y<n;y=y+1) for(x=0;x<n;x=x+2) begin
                index=y*32+x;
                @(negedge clk);
                if(p!==expected[index] || q!==expected[index+1])
                    $fatal(1,"size=%0d dir=%0d trial=%0d idx=%0d got=%0d/%0d want=%0d/%0d",n,v,f,index,p,q,expected[index],expected[index+1]);
                hits=hits+2;
            end
            rd=0;
        end
        $display("PASS streamed DCT RDPCM forward/inverse bypass, inverse TS, %0d samples",hits);
        $finish;
    end
    initial #2000000 $fatal(1,"timeout");
endmodule
