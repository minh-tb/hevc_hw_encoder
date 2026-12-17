// Two VCL segments. Each has two header bytes and 00 00 03 01.
// HM's target for 192 bins after subtracting rawBits/32 is 18 VCL bytes.
module tb_phase6_padding;
    reg clk=0,rst_n=0,first=0,final_nal=0,start=0,stop=0,valid=0,ready=0;
    reg [7:0] data;
    always #1 clk=~clk;
    wire nal_ready,rbsp_ready,out_valid;
    wire [7:0] out_byte;
    nal_writer dut(.clk(clk),.rst_n(rst_n),.picture_start(first),.pad_final(final_nal),
        .picture_bins(32'd2112),.raw_bits_div32(32'd1920),
        .nal_start(start),.nal_end(stop),.nal_type(6'd1),.temporal_id(3'd0),
        .nal_ready(nal_ready),.rbsp_ready(rbsp_ready),.rbsp_byte(data),
        .rbsp_last(1'b0),.rbsp_valid(valid),.out_ready(ready),
        .out_valid(out_valid),.out_byte(out_byte));
    integer n=0,k,i;
    reg [7:0] capture[0:63];
    always @(negedge clk) ready=($urandom%4)!=0;
    always @(posedge clk) if(out_valid && ready) begin
        capture[n]=out_byte; n=n+1;
    end
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(k=0;k<2;k=k+1) begin
            first=k==0; final_nal=k==1; start=1;
            @(negedge clk); first=0; start=0;
            for(i=0;i<3;i=i+1) begin
                valid=1; data=i==2;
                @(posedge clk); while(!rbsp_ready) @(posedge clk);
                @(negedge clk);
            end
            valid=0; stop=1; @(negedge clk); stop=0;
            while(!nal_ready) @(negedge clk);
            if(n!=(k==0 ? 10 : 26)) $fatal(1,"length %0d",n);
        end
        for(i=20;i<26;i=i+1) if(capture[i]!==((i-20)%3==2 ? 3 : 0))
            $fatal(1,"padding byte %0d",i);
        $display("PASS final VCL padding across two segments including EPBs");
        $finish;
    end
    initial #5000 $fatal(1,"timeout");
endmodule
