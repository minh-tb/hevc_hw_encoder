`timescale 1ns/1ps
// Exercise the pass-one write handshake with the actual transform pipeline.
module tb_dct_transpose;
    reg clk=0,rst_n=0,forward=0,req=0,accept=0,read_en=0,dst=0;
    reg [2:0] size;
    reg [1:0] depth;
    reg [9:0] index;
    reg signed [15:0] src[0:1023];
    wire [1:0] go,done;
    wire signed [15:0] p[0:1],q[0:1];
    always #5 clk=~clk;
    genvar g;
    generate for(g=0;g<2;g=g+1) begin: path
        wire [9:0] a,b;
        reg signed [15:0] in_a,in_b;
        always @(posedge clk) begin
            in_a<=src[a];
            in_b<=src[b];
        end
        dct_top #(.STREAM_IO(1),.FOLD_TRANSPOSE(g)) unit(
            .clk(clk),.rst_n(rst_n),.depth_code(depth),.fwd_inv_n(forward),
            .tu_size_log2(size),.is_dst7(dst),.tq_bypass(1'b0),.rdpcm_mode(2'b00),.is_ts(1'b0),
            .in_valid(req),.in_ready(go[g]),.out_valid(done[g]),.out_ready(accept),
            .stream_in_addr0(a),.stream_in_addr1(b),.stream_in_data0(in_a),.stream_in_data1(in_b),
            .stream_out_rd_en0(read_en),.stream_out_rd_en1(read_en),
            .stream_out_rd_addr0(index),.stream_out_rd_addr1(index+10'd1),
            .stream_out_rd_data0(p[g]),.stream_out_rd_data1(q[g]));
    end endgenerate

    integer z,d,trial,i,x,y,n,timeout,checks=0,overlaps=0;
    reg [31:0] seed=32'hd6748357;
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(d=0;d<3;d=d+1) for(z=2;z<=5;z=z+1)
        for(trial=0;trial<4;trial=trial+1) begin
            depth=d; size=z; n=1<<z; forward=trial[0]; dst=z==2 && trial[1];
            for(i=0;i<1024;i=i+1) begin
                seed={seed[30:0],seed[31]^seed[29]^seed[25]^seed[24]};
                src[i]=forward ? $signed(seed[15:0]) >>> (8-2*d) : seed[15:0];
            end
            if(go!==3) $fatal(1,"transform not ready");
            req=1; @(negedge clk); req=0;
            timeout=0;
            while(done!==3 && timeout<6000) begin
                if(done!=0) $fatal(1,"DCT completion diverged size=%0d trial=%0d done=%b",z,trial,done);
                if(path[1].unit.ram_busy && path[1].unit.state==path[1].unit.S_COL_FEED)
                    overlaps=overlaps+1;
                @(negedge clk); timeout=timeout+1;
            end
            if(done!==3) $fatal(1,"timeout size=%0d trial=%0d",z,trial);
            repeat(3) @(negedge clk);
            for(y=0;y<n;y=y+1) for(x=0;x<n;x=x+2) begin
                index=32*y+x; read_en=1;
                @(negedge clk);
                if(done!==3 || ^{p[1],q[1]}===1'bx || p[1]!==p[0] || q[1]!==q[0])
                    $fatal(1,"d=%0d z=%0d trial=%0d idx=%0d got %h %h want %h %h",
                           d,z,trial,index,p[1],q[1],p[0],q[0]);
                checks=checks+2;
            end
            read_en=0; accept=1;
            @(negedge clk); accept=0;
        end
        if(checks!=16320 || overlaps==0) $fatal(1,"coverage");
        $display("PASS folded transpose DCT/DST: %0d values, %0d overlapped drain clocks",checks,overlaps);
        $finish;
    end
endmodule
