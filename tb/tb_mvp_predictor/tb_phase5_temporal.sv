module tb_phase5_temporal;
    mvp_predictor #(.MV_W(12)) dut();
    reg [41:0] a,b;
    reg [63:0] pair;
    initial begin
        if (dut.scale_mv(-1,2,1)!==16'd0 || dut.scale_mv(1,2,1)!==16'd0 ||
            dut.scale_mv(-3,2,1)!==-16'sd1 || dut.scale_mv(3,-2,1)!==-16'sd1 ||
            dut.scale_mv(-16384,1,127)!==16'h8000 ||
            dut.scale_mv(16384,1,127)!==16'h7fff) $fatal(1,"signed scaling");
        a={2'b10,16'd1,12'd2,12'hffe};
        b={2'b10,16'd3,12'd5,12'd4};
        if (dut.col_entry({b,a},0,1,1)!==a || dut.col_entry({b,a},1,1,0)!==b ||
            dut.col_entry({b,a},0,0,1)!==b || dut.col_entry({b,a},1,0,0)!==a)
            $fatal(1,"collocated list selection");
        if (dut.temporal_candidate(0,{42'd0,a},0,1,1,7,3,6,1,1)!==0)
            $fatal(1,"mixed LT/ST");
        b[40]=1;
        if (dut.temporal_candidate(0,{42'd0,a},{b,42'd0},1,1,7,12,6,1,1)!=={1'b1,16'd5,16'd4})
            $fatal(1,"LT centre fallback");
        pair=dut.predictor_pair(0,0,{48'd8,16'd9},0,10,5'b01001,0,20'h01000,0,
                                {12'd0,12'd8,24'd0,12'd2},0,0,0);
        if (pair!==64'h0000000000020000) $fatal(1,"A gates B scaling");
        pair=dut.predictor_pair(0,0,{48'd8,16'd9},0,10,5'b01000,0,20'h01000,0,
                                {12'd0,12'd8,36'd0},0,0,0);
        if (pair!==64'h0000000000040000) $fatal(1,"B scaling");
        $display("PASS signed scaling, spatial gate, temporal list and LT");
        $finish;
    end
endmodule
