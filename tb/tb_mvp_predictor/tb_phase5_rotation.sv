module tb_phase5_rotation;
    reg clk=0,rst_n=0,b=0;
    always #5 clk=~clk;
    wire [19:0] r0,r1;
    wire [4:0] valid;
    mvp_predictor dut(.clk(clk),.rst_n(rst_n),.valid_in(1'b1),.slice_is_b(b),
        .two_refs(1'b1),.temporal_enable(1'b0),.nbr_inter(5'd0),
        .nbr_pred_l0(5'd0),.nbr_pred_l1(5'd0),
        .merge_valid_s2(valid),.merge_ref_l0_s2_flat(r0),.merge_ref_l1_s2_flat(r1));
    initial begin
        #10 rst_n=1;
        #20 if ({valid,r0,r1}!=={5'h1f,20'h10,20'd0}) $fatal(1,"P zeroIdx");
        b=1;
        #20 if ({valid,r0,r1}!=={5'h1f,20'h10,20'h10}) $fatal(1,"B zeroIdx");
        $display("PASS P/B zeroIdx = 0 1 0 0 0");
        $finish;
    end
endmodule
