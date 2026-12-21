// H.265 7.3.8.5. The Palette flag precedes part_mode, including PCM candidates.
module tb_palette_flag;
    reg clk=0,rst_n=0,cu_valid=0,bin_rdy=0;
    reg [1:0] cu_depth=1;
    reg slice_is_intra=1,cu_pred_intra=1,cu_is_split=0,cu_skip=0;
    reg palette_enabled=1,tq_enabled=0,cu_palette=0;
    wire bin_valid,bin_value,bin_is_ep,cu_done;
    wire [7:0] bin_ctx_id;
    always #1 clk=~clk;
    syntax_cu cu(.tq_bypass(1'b1),.cu_merge(1'b0),.cu_merge_idx(3'd0),
        .cu_part_mode(2'd0),.cu_part_mode_3b(3'd0),.amp_enabled(1'b0),
        .cu_cbf(1'b0),.cu_skip_ctx(2'd0),.cu_split_ctx(2'd0),.*);
    reg slice_init=0,snapshot=0,restore=0,upd_valid=0,upd_bin=0;
    reg [1:0] slice_type=0;
    wire init_busy;
    wire [6:0] rd_state;
    reg [7:0] ctx=200;
    ctx_model_store #(.N_CTX(209)) store(.qp_in(7'd22),.rd_ctx_id(ctx),
        .upd_ctx_id(ctx),.*);
    integer cycle=0,flags=0,stalls=0,prev_ctx,count,i,j;
    reg [9:0] stalled;
    reg held=0;
    always @(posedge clk) begin
        cycle<=cycle+1;
        if (held && (!bin_valid || {bin_ctx_id,bin_value,bin_is_ep}!==stalled))
            $fatal(1,"CU changed bin while stalled");
        held<=bin_valid && !bin_rdy;
        stalled<={bin_ctx_id,bin_value,bin_is_ep};
        if (bin_valid && bin_ctx_id==200 && !bin_rdy) stalls=stalls+1;
        if (bin_valid && bin_rdy) begin
            if (bin_ctx_id==200) begin
                if (bin_value!==cu_palette || bin_is_ep!==0 || prev_ctx!=(slice_is_intra ?
                    (tq_enabled ? 185 : cu_depth==3 ? -1 : 0) : 12)) $fatal(1,"Palette bin order");
                flags=flags+1;
            end
            if (palette_enabled && cu_pred_intra && bin_ctx_id==8 && prev_ctx!=200)
                $fatal(1,"part_mode preceded palette_mode_flag");
            if(cu_palette && prev_ctx==200) $fatal(1,"part_mode after Palette");
            prev_ctx=bin_ctx_id;
        end
    end
    always @(negedge clk) bin_rdy<=cycle%3==0;
    task automatic leaf(input integer expected);
        integer before_count;
        begin
            before_count=flags; prev_ctx=-1;
            cu_valid=1; @(negedge clk); cu_valid=0;
            while (!cu_done) @(negedge clk);
            if (flags!=before_count+expected) $fatal(1,"flag count");
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for (i=0;i<3;i=i+1) begin
            slice_type=i; slice_init=1; @(negedge clk); slice_init=0; count=0;
            while(init_busy) begin @(negedge clk); count=count+1; end
            for (j=200;j<=208;j=j+1) begin
                ctx=j; @(negedge clk);
                if(count!=200 || rd_state!==7'd1) $fatal(1,"init cycles=%0d state=%0d",count,rd_state);
                upd_valid=1; upd_bin=0; @(negedge clk); upd_valid=0;
                if(rd_state!==7'd0) $fatal(1,"LPS transition");
            end
            snapshot=1; @(negedge clk); snapshot=0;
            for (j=200;j<=208;j=j+1) begin
                ctx=j; upd_valid=1; @(negedge clk); upd_valid=0;
                if(rd_state!==7'd2) $fatal(1,"MPS transition");
            end
            restore=1; @(negedge clk); restore=0;
            for (j=200;j<=208;j=j+1) begin
                ctx=j; @(negedge clk); if(rd_state!==0) $fatal(1,"row restore %0d",j);
            end
        end
        for(i=0;i<4;i=i+1) begin
            cu_depth=i;
            for(j=0;j<4;j=j+1) begin
                slice_is_intra=j[0]; tq_enabled=j[1]; leaf(i!=0);
            if(i!=0) begin cu_palette=1; leaf(1); cu_palette=0; end
            end
        end
        cu_depth=1; cu_is_split=1; leaf(0); cu_is_split=0;
        palette_enabled=0; leaf(0); palette_enabled=1;
        slice_is_intra=0; cu_pred_intra=0; leaf(0); cu_skip=1; leaf(0);
        if (flags!=24 || !stalls) $fatal(1,"missing coverage");
        $display("PASS %0d Palette flag bins, %0d stalls, I/P/B initialization and WPP restore",flags,stalls);
        $finish;
    end
    initial #20000 $fatal(1,"timeout");
endmodule
