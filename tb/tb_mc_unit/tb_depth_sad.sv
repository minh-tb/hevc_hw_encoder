module tb_depth_sad;
    reg clk=0,rst_n=0,valid_in=0;
    reg [1:0] depth_code;
    reg [191:0] orig_flat,ref_flat;
    wire valid_out;
    wire [11:0] sad_out;
    integer i,d,k,peak,a,b,expected;
    always #1 clk=!clk;
    sad_4x4 #(.PIXEL_WIDTH(12)) dut(.*);
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(d=8;d<=12;d=d+2) begin
            depth_code=(d-8)/2; peak=(1<<d)-1;
            for(k=0;k<200;k=k+1) begin
                expected=0;
                for(i=0;i<16;i=i+1) begin
                    a=k==0 ? peak : $urandom&peak;
                    b=k==0 ? 0 : $urandom&peak;
                    orig_flat[12*i+:12]=a; ref_flat[12*i+:12]=b;
                    expected=expected+(a>b ? a-b : b-a);
                end
                expected=expected>>(d-8);
                valid_in=1; @(negedge clk); valid_in=0;
                while(!valid_out) @(negedge clk);
                if(sad_out!==expected) $fatal(1,"depth=%0d got=%0d expected=%0d",d,sad_out,expected);
            end
            $display("PASS %0d-bit SAD 200 blocks",d);
        end
        $finish;
    end
    initial #20000 $fatal(1,"timeout");
endmodule
