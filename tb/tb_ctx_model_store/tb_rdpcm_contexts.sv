`timescale 1ns/1ps
module tb_rdpcm_contexts;
    reg clk=0,rst_n=0,start=0,snapshot=0,restore=0,update=0;
    reg [1:0] kind;
    reg [6:0] qp;
    reg [7:0] id;
    wire [6:0] value;
    wire busy;
    always #5 clk=~clk;
    ctx_model_store #(.N_CTX(200)) dut(.clk(clk), .rst_n(rst_n),
        .snapshot(snapshot), .restore(restore), .slice_init(start), .slice_type(kind),
        .qp_in(qp), .rd_ctx_id(id), .rd_state(value), .upd_valid(update),
        .upd_ctx_id(id), .upd_bin(1'b1), .init_busy(busy));
    integer i,j,k,s,expectation,checks=0;
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for(k=0;k<3;k=k+1) for(j=0;j<52;j=j+1) begin
            kind=k; qp=j; start=1;
            @(negedge clk); start=0;
            while (busy) @(negedge clk);
            s=k==2 ? 64 : 72 + ((-5*j)>>>4);
            expectation=s>=64 ? 2*(s-64)+1 : 2*(63-s);
            snapshot=1; @(negedge clk); snapshot=0;
            for(i=186;i<200;i=i+1) begin
                id=i; #1;
                if(value!==(i>=190 ? 1 : expectation)) $fatal(1,"init st=%0d qp=%0d ctx=%0d got=%0d want=%0d",k,j,i,value,expectation);
                update=1; @(negedge clk); update=0;
                if(value===(i>=190 ? 1 : expectation)) $fatal(1,"frozen ctx");
            end
            restore=1; @(negedge clk); restore=0;
            for(i=186;i<200;i=i+1) begin
                id=i; #1;
                if(value!==(i>=190 ? 1 : expectation)) $fatal(1,"lost row ctx");
                checks=checks+1;
            end
            @(negedge clk);
        end
        $display("PASS RDPCM/CCP %0d I/P/B context init, update, WPP restore checks",checks);
        $finish;
    end
endmodule
