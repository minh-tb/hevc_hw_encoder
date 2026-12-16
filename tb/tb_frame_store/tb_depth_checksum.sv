// D.3.19 checksum, including the low/high coordinate bytes and a short tail.
module tb_depth_checksum #(parameter MONO=0, FORMAT=MONO ? 0 : 1);
    wire [1:0] chroma_format=FORMAT;
    reg clk=0, rst_n=0, frame_clear=0, start=0, ready=0, valid=0, last=0;
    reg [1:0] depth_code;
    reg [11:0] pixel;
    wire active, hash_valid, request;
    wire [31:0] hash_y,hash_cb,hash_cr;
    wire [11:0] x,y;
    wire [6:0] count;
    wire [1:0] comp;
    wire [11:0] active_width=264,active_height=8;
    pic_hash_calc #(.PIXEL_WIDTH(12)) dut(.*);
    always #1 clk=!clk;
    integer depth,c,i,j,w,h,mask,beats,stall,ref_sum[0:2];
    initial begin
        repeat(4) @(negedge clk);
        rst_n=1;
        for(depth=8;depth<=12;depth=depth+2) begin
            depth_code=(depth-8)/2;
            frame_clear=1; @(negedge clk); frame_clear=0;
            start=1; @(negedge clk); start=0;
            stall=0;
            ref_sum[1]=0; ref_sum[2]=0;
            for(c=0;c<(FORMAT==0 ? 1 : 3);c=c+1) begin
                w=(c==0 || FORMAT==3) ? 264 : 132;
                h=(c==0 || FORMAT!=1) ? 8 : 4;
                ref_sum[c]=0;
                for(j=0;j<h;j=j+1) for(i=0;i<w;i=i+1) begin
                    if(i%64==0) begin
                        beats=w-i>64 ? 64 : w-i;
                        if(request!==1 || count!==beats) $fatal(1,"read count");
                        @(negedge clk); ready=1; @(negedge clk); ready=0;
                    end
                    if(i%7==2) begin @(negedge clk); stall=stall+1; end
                    if(x!==i || y!==j || comp!==c) $fatal(1,"raster");
                    mask=(i&255)^(i>>8)^j;
                    pixel=(i*79+j*711+c*251+17)&((1<<depth)-1);
                    ref_sum[c]=ref_sum[c]+((pixel&255)^mask);
                    if(depth>8) ref_sum[c]=ref_sum[c]+((pixel>>8)^mask);
                    valid=1; last=beats==1; @(negedge clk);
                    valid=0; last=0; beats=beats-1;
                end
            end
            if(hash_valid!==1 || active!==0 || hash_y!==ref_sum[0] ||
               hash_cb!==ref_sum[1] || hash_cr!==ref_sum[2]) $fatal(1,"checksum depth=%0d",depth);
            $display("PASS checksum %0d-bit Y=%0d Cb=%0d Cr=%0d stalls=%0d",depth,hash_y,hash_cb,hash_cr,stall);
        end
        $finish;
    end
    initial #100000 $fatal(1,"timeout");
endmodule
