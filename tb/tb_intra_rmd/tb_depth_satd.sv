module tb_depth_satd;
    reg clk=0,rst_n=0,start=0;
    reg signed [12:0] diff [0:15];
    wire done;
    wire [17:0] satd_out;
    integer k,i,j,sum,expected,peak,parity;
    always #1 clk=~clk;
    hadamard_satd_4x4 #(.PIXEL_WIDTH(12)) dut(.clk(clk),.rst_n(rst_n),.start(start),
        .diff_0(diff[0]), .diff_1(diff[1]), .diff_2(diff[2]), .diff_3(diff[3]),
        .diff_4(diff[4]), .diff_5(diff[5]), .diff_6(diff[6]), .diff_7(diff[7]),
        .diff_8(diff[8]), .diff_9(diff[9]), .diff_10(diff[10]), .diff_11(diff[11]),
        .diff_12(diff[12]), .diff_13(diff[13]), .diff_14(diff[14]), .diff_15(diff[15]),
        .done(done),.satd_out(satd_out));
    initial begin
        repeat(3) @(negedge clk); rst_n=1; peak=0;
        for(k=0;k<500;k=k+1) begin
            for(i=0;i<16;i=i+1)
                diff[i]=k==0 ? 4095 : k==1 ? -4095 :
                    k<100 ? (($urandom&1) ? 4095 : -4095) : ($urandom%8191)-4095;
            // Walsh transform magnitudes are independent of output permutation.
            expected=0;
            for(j=0;j<16;j=j+1) begin
                sum=0;
                for(i=0;i<16;i=i+1) begin
                    parity=^(i&j);
                    sum=sum+(parity ? -diff[i] : diff[i]);
                end
                expected=expected+(sum<0 ? -sum : sum);
            end
            expected=(expected+1)>>1;
            if(expected>peak) peak=expected;
            start=1; @(negedge clk); start=0;
            while(!done) @(negedge clk);
            if(satd_out!==expected) $fatal(1,"test=%0d actual=%0d expected=%0d",k,satd_out,expected);
        end
        if(peak<65536) $fatal(1,"no wide SATD");
        $display("PASS 500 signed 12-bit residual blocks peak SATD=%0d",peak);
        $finish;
    end
    initial #10000 $fatal(1,"timeout");
endmodule
