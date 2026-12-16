module tb_depth_intra #(parameter BYPASS_RDPCM=0);
    wire disable_angular_edge = BYPASS_RDPCM!=0;
    wire chroma_444 = 1'b0;
    reg clk=0,rst_n=0,ref_valid=0,ref_last=0,is_luma=1;
    reg [1:0] depth_code;
    reg [2:0] pu_size_log2;
    reg [5:0] intra_mode;
    reg [11:0] ref_sample;
    reg [7:0] ref_idx;
    wire ref_ready,out_valid,out_last;
    wire [11:0] out_pixel;
    wire [5:0] out_x,out_y;
    integer ticks=0,depth,mode,l2,n,i,count,peak,clipped,seen,hits;
    wire out_ready=ticks%7!=2;
    always #1 clk=!clk;
    always @(posedge clk) ticks<=ticks+1;
    intra_pred_top #(.PIXEL_WIDTH(12)) dut(.*);
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(depth=8;depth<=12;depth=depth+2) begin
            depth_code=(depth-8)/2;
            peak=(1<<depth)-1;
            seen=0; hits=0;
            for(l2=2;l2<=5;l2=l2+1) for(mode=0;mode<35;mode=mode+1) begin
                n=1<<l2; pu_size_log2=l2; intra_mode=mode;
                clipped=l2<5 && (mode==10 || mode==26);
                for(i=0;i<=4*n;i=i+1) begin
                    ref_valid=1; ref_idx=i; ref_last=i==4*n;
                    ref_sample=clipped && i==0 ? (BYPASS_RDPCM ? peak : 0) :
                           clipped && BYPASS_RDPCM ? peak/2 : peak;
                    @(posedge clk); while(!ref_ready) @(posedge clk);
                    @(negedge clk);
                end
                ref_valid=0; ref_last=0;
                count=0;
                while(count<n*n) begin
                    @(posedge clk);
                    if(out_valid && out_ready) begin
                        count=count+1; seen=seen+1;
                        if(out_pixel!==(clipped && BYPASS_RDPCM ? peak/2 : peak) || out_last!==(count==n*n))
                            $fatal(1,"depth=%0d pred=%0d size=%0d mode=%0d x/y=%0d/%0d n=%0d",
                                   depth,out_pixel,n,mode,out_x,out_y,count);
                        if(clipped && ((mode==10 && out_y==0) || (mode==26 && out_x==0))) hits=hits+1;
                    end
                end
                repeat(3) @(negedge clk);
            end
            if(hits!=56) $fatal(1,"missing clipped edges");
            $display("PASS %0d-bit intra 35 modes x 4 sizes samples=%0d clipped=%0d",depth,seen,hits);
        end
        $finish;
    end
    initial #1000000 $fatal(1,"timeout");
endmodule
