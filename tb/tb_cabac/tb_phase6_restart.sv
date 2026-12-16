// Regression for independent arithmetic restart after a completed finish.
module tb_phase6_restart;
    reg snapshot=0,restore=0;
    reg clk=0,rst_n=0,init=0,restart=0,trm=0,flush=0,trm_value=1;
    always #1 clk=~clk;
    wire busy,done,init_busy;
    cabac_enc_top dut(.clk(clk),.chroma_format(2'd1),.rst_n(rst_n),.slice_init(init),
        .snapshot(snapshot),.restore(restore),.subset_trm(1'b0),
        .arithmetic_restart(restart),.slice_type(2'd2),.qp_in(7'd22),
        .cu_req(1'b0),.pred_req(1'b0),.coeff_req(1'b0),.sao_req(1'b0),
        .ctu_sao_delay_en(1'b0),.ctu_bin_drain_en(1'b0),.ctu_fe_done(1'b0),
        .trm_req(trm),.trm_bin_val(trm_value),.flush_req(flush),.flush_done(done),
        .byte_ready(1'b1),.enc_busy(busy),.ctx_init_busy(init_busy));
    reg [6:0] saved[0:185];
    integer i;
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1; init=1;
        @(negedge clk); init=0;
        while(init_busy) @(negedge clk);
        // Dirty every state so accidental reinitialization is observable.
        for(i=0;i<186;i=i+1) begin
            saved[i]=(i+9)%126;
            dut.u_ctx.ctx_mem[i]=saved[i];
        end
        trm=1;
        @(negedge clk); trm=0;
        repeat(3) @(negedge clk);
        while(busy) @(negedge clk);
        if(dut.u_rc.range_r!==256) $fatal(1,"termination not exercised");
        flush=1; @(negedge clk); flush=0;
        while(!done) @(negedge clk);
        // Finish resets the arithmetic registers too. Disturb the range again
        // to make the explicit restart input observable independently.
        @(negedge clk); trm_value=0; trm=1;
        @(negedge clk); trm=0;
        if(dut.u_rc.range_r!==508) $fatal(1,"expected 508 after TRM(0)");
        restart=1; @(negedge clk); restart=0;
        if(dut.u_rc.range_r!==510 || dut.u_rc.low_r!==0 || dut.u_rc.bits_left!==23 ||
            dut.u_rc.num_ff!==0 || init_busy) $fatal(1,"arithmetic reset");
        repeat(190) @(negedge clk);
        for(i=0;i<186;i=i+1)
            if(dut.u_ctx.ctx_mem[i]!==saved[i]) $fatal(1,"context %0d lost",i);
        snapshot=1; @(negedge clk); snapshot=0;
        for(i=0;i<186;i=i+1) dut.u_ctx.ctx_mem[i]=saved[i]^7'h7f;
        restore=1; restart=1; @(negedge clk); restore=0; restart=0;
        for(i=0;i<186;i=i+1)
            if(dut.u_ctx.ctx_mem[i]!==saved[i]) $fatal(1,"context %0d not restored",i);
        $display("PASS arithmetic restart and row restore preserved 186 states");
        $finish;
    end
    initial #5000 $fatal(1,"timeout");
endmodule
