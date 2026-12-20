`timescale 1ns / 1ps
module tb_ibc_probe;
    reg clk=0,rst_n=0,frame_start=0,enable=0,start=0,accept=0;
    always #5 clk=~clk;
    reg [8:0] x,y,ref_x,ref_y;
    reg [5:0] cols=30;
    reg [39:0] samples=40'h123456789a;
    wire done,match,query,req_valid,rsp_ready;
    wire [8:0] candidate_x,candidate_y;
    wire [11:0] req_ctu;
    wire [3:0] req_x,req_y;
    reg ready=0,result_valid=0,hit,req_ready=0,rsp_valid=0;
    reg [159:0] rsp_data;
    ibc_probe dut(.*);
    integer accepted=0,rejected=0,misses=0;
    task automatic repeat_probe;
        begin
            // The previous probe verified the immutable row at (32,18).
            x=34;y=18;ref_x=32;ref_y=18;start=1;ready=1;
            do @(posedge clk);while(!query);
            @(negedge clk);ready=0;result_valid=1;hit=1;
            @(negedge clk);result_valid=0;hit=0;
            while(!done) begin
                if(req_valid) $fatal(1,"repeated immutable seed read again");
                @(negedge clk);
            end
            if(!match || candidate_x!=32 || candidate_y!=18) $fatal(1,"seed reuse");
            accept=1;@(negedge clk);start=0;accept=0;
            frame_start=1;@(negedge clk);frame_start=0;
        end
    endtask
    task automatic trial(input integer cx,cy,rx,ry,input bit found,legal,correct);
        begin
            x=cx;y=cy;ref_x=rx;ref_y=ry;start=1;
            repeat(2) @(negedge clk);ready=1;
            do @(posedge clk);while(!query);
            @(negedge clk); ready=0;result_valid=1;hit=found;
            @(negedge clk);result_valid=0;hit=0;ref_x=0;ref_y=0;
            if(found && legal) begin
                while(!req_valid) @(negedge clk);
                repeat(3) begin
                    if(!req_valid || req_ctu!==(ry/8)*cols+rx/8 || req_x!==2*(rx%8) || req_y!==2*(ry%8))
                        $fatal(1,"bad or unstable fetch at %d,%d",rx,ry);
                    @(negedge clk);
                end
                req_ready=1;@(negedge clk);req_ready=0;
                repeat(4) @(negedge clk);
                rsp_data={120'd0,correct?samples:~samples};rsp_valid=1;
                do @(posedge clk);while(!rsp_ready);
                @(negedge clk);rsp_valid=0;
            end
            while(!done) begin
                if(req_valid) $fatal(1,"unexpected fetch");
                @(negedge clk);
            end
            repeat(3) begin
                if(!done || query || req_valid || match!==(found && legal && correct)) $fatal(1,"wrong result at %d,%d",rx,ry);
                if(match && (candidate_x!==rx || candidate_y!==ry)) $fatal(1,"unstable candidate");
                @(negedge clk);
            end
            if(match) accepted=accepted+1;else if(!found) misses=misses+1;else rejected=rejected+1;
            accept=1;@(negedge clk);accept=0;start=0;@(negedge clk);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk);rst_n=1;start=1;ready=1;
        repeat(3) @(negedge clk);
        if(query || req_valid || !done) $fatal(1,"disabled");
        enable=1;start=0;ready=0;frame_start=1;@(negedge clk);frame_start=0;
        trial(33,18,0,0,0,0,0);
        trial(33,18,33,18,1,0,0);
        trial(33,18,34,18,1,0,0);
        trial(33,18,32,19,1,0,0); // lower Z address is required
        trial(33,18,32,18,1,1,1);
        repeat_probe();
        trial(33,18,32,18,1,1,1);
        trial(33,18,16,23,1,1,1); // left CTU, later sample row
        trial(33,18, 8,24,1,0,0); // later CTU row
        trial(33,18,47,15,1,1,1); // eq. 8-106, difference is exactly 1
        trial(33,18,48,15,1,0,0);
        trial(33,18,55, 7,1,1,1);
        trial(33,18,56, 7,1,0,0);
        trial(33,18,17, 2,1,1,0); // two different anchors with the same signature
        trial(239,127,235,126,1,1,1);
        if(accepted!=6 || rejected!=7 || misses!=1) $fatal(1,"coverage");
        $display("PASS IBC probes accepted=%0d rejected=%0d misses=%0d",accepted,rejected,misses);
        $finish;
    end
    initial #16000 $fatal(1,"timeout");
endmodule
