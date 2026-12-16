module tb_phase6_pcm #(parameter W=10, MONO=0);
    localparam WIDTH=W==8 ? 12 : W;
    wire monochrome=MONO;
    wire [1:0] depth_code=(W-8)/2;
    reg clk=0,rst_n=0,start=0,valid=0,ready=0;
    always #1 clk=~clk;
    wire take,active,byte_valid,restart;
    wire [7:0] byte_out;
    reg [WIDTH-1:0] pel;
    reg [1:0] depth;
    reg [18431:0] stream;
    integer i,n,k,count;
    pcm_output #(.PIXEL_WIDTH(WIDTH)) dut(.*);
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(k=1;k<=3;k=k+1) begin
            n=(MONO ? 4096 : 6144)>>(2*k);
            depth=k;
            for(i=0;i<n;i=i+1) stream[18431-i*W-:W]=(i*79+37);
            i=0; count=0;
            start=1; @(negedge clk); start=0;
            while(!restart) begin
                valid=(i<n) && ($urandom%4!=0);
                ready=$urandom%3!=0;
                pel=stream[18431-i*W-:W];
                @(posedge clk);
                if(valid && take) i=i+1;
                if(byte_valid && ready) begin
                    if(byte_out!==stream[18431-count*8-:8]) $fatal(1,"PCM byte %0d",count);
                    count=count+1;
                end
                @(negedge clk);
            end
            if(i!=n || count*8!=n*W) $fatal(1,"PCM length");
            @(negedge clk);
        end
        $display("PASS 8/16/32 PCM MSB-first under backpressure");
        $finish;
    end
    initial #50000 $fatal(1,"PCM timeout");
endmodule
