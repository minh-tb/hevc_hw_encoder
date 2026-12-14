module tb_phase6_budget;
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
            repeat(14628) @(negedge clk);
            read_step=4; end_ctu=1;
            @(negedge clk); end_ctu=0; read_step=1;
            @(negedge clk); read_step=0;
            @(negedge clk);
            if(error || dut.reads!=0) $fatal(1,"legal boundary");
        end
        read_step=1;
        repeat(102401) @(negedge clk);
        read_step=0; @(negedge clk);
        if(!error) $fatal(1,"over-limit CTU not detected");
        init=1; @(negedge clk);
        if(error) $fatal(1,"new picture");
        $display("PASS Main10 102400 allowed, 102401 flagged, termination excluded");
        $finish;
    end
endmodule
