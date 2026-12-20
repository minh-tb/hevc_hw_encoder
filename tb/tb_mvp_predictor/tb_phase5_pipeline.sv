// Check all four AMVP pairs and both Merge outputs against the original
// combinational equations. A request holds its inputs until the response.
module tb_phase5_pipeline;
    reg clk=0, rst_n=0, req=0;
    always #5 clk=~clk;
    reg [4:0] p0,p1;
    reg [59:0] x0,y0,x1,y1;
    reg [19:0] idx0,idx1;
    reg [83:0] br,ctr;
    reg [15:0] poc,cpoc;
    reg [63:0] refs;
    reg [3:0] lt;
    reg [8:0] flags;
    wire [1:0] valid,done;
    wire [368:0] first [0:1];
    wire [294:0] second [0:1];
    for (genvar i=0; i<2; i=i+1) begin : dut
        wire [63:0] a0,a1;
        wire [23:0] ax,ay,bx,by;
        wire [4:0] mv,sv;
        wire [59:0] mx,my,sx,sy,tx,ty;
        wire [19:0] mr,sr,tr;
        wire [9:0] dir;
        mvp_predictor #(.MV_W(12),.PIPELINED(i)) u (
            .clk(clk),.rst_n(rst_n),.valid_in(req),.valid_out(valid[i]),.merge_valid_out(done[i]),
            .two_refs(flags[0]),.temporal_enable(flags[1]),.slice_is_b(flags[2]),
            .no_backward(flags[3]),.col_from_l0(flags[4]),.mask_a1(flags[5]),.mask_b1(flags[6]),
            .bipred_restricted(flags[7]),.same_ref_poc_l0_l1(flags[8]),
            .cur_poc(poc),.col_poc(cpoc),.ref_pocs(refs),.ref_long(lt),.col_br(br),.col_ctr(ctr),
            .target_ref_idx(4'b0),.target_ref_idx_l1(4'b0),.nbr_inter(p0|p1),
            .nbr_pred_l0(p0),.nbr_pred_l1(p1),.nbr_ref_flat(idx0),.nbr_ref_l1_flat(idx1),
            .nbr_mv_x_flat(x0),.nbr_mv_y_flat(y0),.nbr_mv_l1_x_flat(x1),.nbr_mv_l1_y_flat(y1),
            .alt0(a0),.alt1(a1),.amvp_mv_x_flat(ax),.amvp_mv_y_flat(ay),
            .amvp_mv_l1_x_flat(bx),.amvp_mv_l1_y_flat(by),
            .merge_valid(mv),.merge_mv_x_flat(mx),.merge_mv_y_flat(my),.merge_ref_flat(mr),
            .merge_valid_s2(sv),.merge_dir_s2_flat(dir),.merge_ref_l0_s2_flat(sr),.merge_ref_l1_s2_flat(tr),
            .merge_mv_l0_x_s2_flat(sx),.merge_mv_l0_y_s2_flat(sy),
            .merge_mv_l1_x_s2_flat(tx),.merge_mv_l1_y_s2_flat(ty));
        assign first[i]={a0,a1,ax,ay,bx,by,mv,mx,my,mr};
        assign second[i]={sv,dir,sr,tr,sx,sy,tx,ty};
    end
    integer n,cycles;
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1;
        // 8.5.3.2.6. With temporal MVP disabled the opposite list
        // still supplies a scaled spatial predictor. POC 1 between 0 and 2.
        // The A1 source (0,+16) must yield L1 (0,-16) before adding MVD.
        flags=9'b000000100; poc=1; cpoc=0; refs={16'd0,16'd2,16'd0,16'd0};
        p0=1; p1=0; x0=0; y0=16; x1=0; y1=0; idx0=0; idx1=0; lt=0;
        br=0; ctr=0; req=1;
        @(negedge clk); req=0; cycles=0;
        while (valid[1]!==1) begin
            if (cycles>32) $fatal(1,"spatial scaling timeout");
            @(negedge clk); cycles=cycles+1;
        end
        if (dut[0].by[11:0]!==-12'sd16 || dut[1].by[11:0]!==-12'sd16 ||
            dut[1].by[23:12]!==0 || dut[1].ay[11:0]!==16)
            $fatal(1,"single-ref spatial L1 scaling without TMVP got %0d",
                   $signed(dut[1].by[11:0]));
        $display("PASS single-reference B spatial L1 predictor (0,-16) without TMVP");
        @(negedge clk);
        for (n=0;n<4096;n=n+1) begin
            flags=$urandom;
            p0=$urandom; p1=$urandom;
            if (n%3==0) begin p0[1:0]=0; p1[1:0]=0; end
            {x0,y0,x1,y1}={$urandom,$urandom,$urandom,$urandom,$urandom,$urandom,$urandom,$urandom};
            idx0=$urandom & 20'h11111; idx1=$urandom & 20'h11111;
            br={$urandom,$urandom,$urandom}; ctr={$urandom,$urandom,$urandom};
            refs={$urandom,$urandom}; poc=$urandom; cpoc=$urandom; lt=$urandom;
            if (n%2==0) begin
                poc=128; cpoc=124; lt=0;
                refs=refs & 64'h00ff00ff00ff00ff;
                br[39:24]=br[31:24]; ctr[39:24]=ctr[31:24];
                br[81:66]=br[73:66]; ctr[81:66]=ctr[73:66];
            end
            if (n%7==0) refs[47:32]=refs[15:0];
            req=1;
            @(negedge clk);
            req=0;
            cycles=0;
            while (valid[1]!==1) begin
                if (cycles>32 || done[1]) $fatal(1,"AMVP handshake");
                @(negedge clk);
                cycles=cycles+1;
            end
            if (cycles==0 || first[0]!==first[1] || ^first[1]===1'bx)
                $fatal(1,"AMVP case %d want %h got %h",n,first[0],first[1]);
            @(negedge clk);
            if (valid[1] || !done[1] || second[0]!==second[1] || ^second[1]===1'bx)
                $fatal(1,"Merge case %d want %h got %h",n,second[0],second[1]);
        end
        $display("PASS 4096 pipelined AMVP and Merge comparisons");
        $finish;
    end
endmodule
