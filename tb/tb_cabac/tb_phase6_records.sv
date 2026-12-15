// Two entire CTUs before the first drain, with stalls and a bank wrap.
module tb_phase6_records #(parameter W=10);
    reg clk=0, rst_n=0, clear=0, seal=0, retire=0, drain=0;
    reg valid=0, ready=0;
    reg [1:0] tag_in;
    reg [W-1:0] data_in;
    wire in_ready, out_valid, done, overflow;
    wire [1:0] tag_out;
    wire [W-1:0] data_out;
    reg [W+1:0] expected[0:300000];
    integer n=0,r=0,i,j;
    always #1 clk=~clk;
    cabac_record_buffer #(.PIXEL_WIDTH(W)) dut(.*);
    task automatic put(input [1:0] t, input [W-1:0] d);
        begin
            @(negedge clk);
            valid=1; tag_in=t; data_in=d;
            @(posedge clk);
            while(!in_ready) @(posedge clk);
            expected[n]={t,d}; n=n+1;
        end
    endtask
    task automatic finish_ctu;
        begin
            @(negedge clk); valid=0; seal=1;
            @(negedge clk); seal=0;
        end
    endtask
    task automatic take;
        begin
            @(negedge clk); drain=1;
            while (!done) begin
                ready=($urandom%4)!=0;
                @(posedge clk);
                if(out_valid && ready) begin
                    if(r>=n || {tag_out,data_out}!==expected[r])
                        $fatal(1,"record %0d expected %h got %h",r,expected[r],{tag_out,data_out});
                    r=r+1;
                end
                @(negedge clk);
            end
            drain=0; retire=1;
            @(negedge clk); retire=0;
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for(i=0;i<6144;i=i+1) begin
            // More regular bins than HM emits per dense coefficient.
            put(0,{1'b0,i[0],8'd57});
            put(0,9'h151); put(0,9'h17f);
            put(1,i[0]); // sign
            for(j=0;j<24;j=j+1) put(1,((1023^i)>> (j%10))&1);
        end
        finish_ctu();
        for(i=0;i<4;i=i+1) begin
            put(2,1);
            for(j=0;j<1536;j=j+1) put(3,(j*19+i)&((1<<W)-1));
        end
        finish_ctu();
        if(in_ready) $fatal(1,"third CTU accepted without credit");
        take();
        for(i=0;i<65536;i=i+1) put(0,i%186);
        finish_ctu();
        take(); take();
        if(overflow || r!=n) $fatal(1,"lost data");
        put(1,1); finish_ctu(); take();
        if(overflow || r!=n) $fatal(1,"short tail");
        $display("PASS %0d events, dense residual + four PCM blocks + full bank",n);
        $finish;
    end
    initial #3000000 $fatal(1,"timeout");
endmodule
