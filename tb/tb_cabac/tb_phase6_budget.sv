module tb_phase6_budget #(parameter W=10, MONO=0);
    localparam integer LIMIT=5*(MONO ? 4096 : 6144)*W/3;
    wire monochrome=MONO;
    wire [1:0] depth_code=(W-8)/2;
    reg clk=0,rst_n=0,init=0,end_ctu=0;
    reg [2:0] read_step=0;
    wire error;
    always #1 clk=~clk;
    ctu_read_budget dut(.*);
    initial begin
        repeat(4) @(negedge clk);
        rst_n=1;
        repeat(2) begin
            read_step=7;
            repeat(LIMIT/7) @(negedge clk);
            read_step=LIMIT%7; end_ctu=1;
            @(negedge clk); end_ctu=0; read_step=1;
            @(negedge clk); read_step=0;
            @(negedge clk);
            if(error || dut.reads!=0) $fatal(1,"legal boundary");
        end
        read_step=1;
        repeat(LIMIT+1) @(negedge clk);
        read_step=0; @(negedge clk);
        if(!error) $fatal(1,"over-limit CTU not detected");
        init=1; @(negedge clk);
        if(error) $fatal(1,"new picture");
        $display("PASS %0d-bit %0d allowed, %0d flagged, termination excluded", W,LIMIT,LIMIT+1);
        $finish;
    end
endmodule
