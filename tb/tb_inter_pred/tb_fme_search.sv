`timescale 1ns/1ps
// Compare each reference request and every 4x4 cost, then the winning MV.
// The two searches run independently and see different AXI stalls.
module tb_fme_search;
    reg clk=0, rst_n=0, start=0, weighted, refine, rect;
    always #5 clk=~clk;
    reg [1:0] depth, mode;
    reg [2:0] size;
    reg signed [11:0] ex, ey;
    reg [15:0] tap0, tap1;
    reg [191:0] orig [0:15];
    reg [1:0] response=0, ready=0;
    reg [1727:0] patch [0:1];
    wire [1:0] req, done, cost_valid;
    wire [3:0] tile [0:1];
    wire signed [11:0] rx [0:1], ry [0:1], mx [0:1], my [0:1];
    wire [19:0] sad [0:1];
    wire [11:0] cost [0:1];
    genvar g;
    generate for (g=0;g<2;g=g+1) begin : search
        fme_search #(.PIXEL_WIDTH(12),.BEST_SAD_W(20),.COST_W(22),.SHARED_FIR(g)) dut (
            .clk(clk),.rst_n(rst_n),.depth_code(depth),.fme_start(start),.fme_done(done[g]),
            .weighted(weighted),.tap_current(tap1),.tap0(tap0),
            .cu_x(6'd16),.cu_y(6'd8),.cu_orig_flat(orig[0]),
            .tz_best_mv_x(-10'sd3),.tz_best_mv_y(10'sd2),.tz_best_sad(20'd3041),
            .ref_req_valid(req[g]),.ref_req_x(rx[g]),.ref_req_y(ry[g]),.ref_req_ready(ready[g]),
            .ref_resp_valid(response[g]),.ref_resp_y_flat(patch[g]),
            .fme_mv_x(mx[g]),.fme_mv_y(my[g]),.fme_sad(sad[g]),
            .cu_size_log2(size),.mvp_x_qp(-12'sd3),.mvp_y_qp(12'sd2),.lambda_motion_q8(18'd183),
            .orig_tile_idx(tile[g]),.orig_tile_data(orig[tile[g]]),
            .eval_mode_in(mode),.bi_refine_en(refine),.eval_mv_x_qp(ex),.eval_mv_y_qp(ey),
            .pu_rect_en(rect),.pu_grid_w(3'd2),.pu_grid_h(3'd1),.pu_stride_8(1'b1));
        assign cost_valid[g] = dut.sad_valid_out;
        assign cost[g] = dut.tile_sad_val;
    end endgenerate

    // Each shared-filter request must retire exactly one SAD before the
    // next filter result. Prove that the next point can start on return.
    integer overlaps=0, outstanding=0;
    always @(posedge clk) if (rst_n) begin
        if (search[1].dut.filter_valid_out) begin
            if (outstanding) $fatal(1,"FME score overwritten");
            if (search[1].dut.selected_phase.u_filter.valid_in)
                overlaps=overlaps+1;
            outstanding=1;
        end
        if (cost_valid[1]) begin
            if (!outstanding) $fatal(1,"SAD without prediction");
            outstanding=0;
        end
        if (done[1] && outstanding) $fatal(1,"unconsumed final cost");
    end

    integer remaining [0:1], requests [0:1], costs [0:1];
    reg [23:0] coords [0:1][0:7];
    reg [11:0] trace_cost [0:1][0:71];
    reg [43:0] result [0:1];
    reg [1:0] finished;
    integer n,d,i,j,k,m,p,t,limit,total,compares,stalls,bidir;
    reg [31:0] seed;
    initial begin
        total=0; compares=0; stalls=0; bidir=0;
        repeat(4) @(negedge clk);
        rst_n=1;
        for (d=0; d<3; d=d+1) for (n=0; n<12; n=n+1) begin
            depth=d; limit=(256<<(2*d))-1;
            size=2+n%5; rect=(n>=10); weighted=n[0]; refine=n[1];
            tap0=16'hf33b; tap1=16'h163e;
            for (i=0;i<16;i=i+1) for (j=0;j<16;j=j+1)
                orig[i][12*j+:12]=$urandom & limit;
            // Save L0 before the matching bi-predictive search.
            for (m=0; m<4; m=m+1) begin
                mode=m; ex=-16+((n+m)%4); ey=4+((n+2*m)%4);
                finished=0;
                for (k=0;k<2;k=k+1) begin
                    requests[k]=0; costs[k]=0; remaining[k]=0;
                end
                start=1; @(negedge clk); start=0;
                for (t=0;t<4000 && finished!=3;t=t+1) begin
                    ready=0; response=0;
                    for (k=0;k<2;k=k+1) begin
                        if (done[k]) begin
                            if (finished[k]) $fatal(1,"duplicate completion");
                            finished[k]=1; result[k]={mx[k],my[k],sad[k]};
                        end
                        if (cost_valid[k]) begin
                            if (costs[k]>=72) $fatal(1,"too many candidates");
                            trace_cost[k][costs[k]]=cost[k];
                            costs[k]=costs[k]+1;
                        end
                        if (remaining[k]>0) begin
                            remaining[k]=remaining[k]-1;
                            response[k]=(remaining[k]==0);
                        end else if (req[k]) begin
                            ready[k]=$urandom_range(0,2)!=0;
                            if (!ready[k]) stalls=stalls+1;
                            else begin
                                if (requests[k]>=8) $fatal(1,"too many requests");
                                coords[k][requests[k]]={rx[k],ry[k]};
                                requests[k]=requests[k]+1;
                                remaining[k]=$urandom_range(1,5);
                                seed={d[1:0],n[3:0],mode,rx[k],ry[k]};
                                for (p=0;p<144;p=p+1) begin
                                    seed=seed*32'd1664525+32'd1013904223;
                                    patch[k][p*12+:12]=(seed>>13) & limit;
                                end
                            end
                        end
                    end
                    @(negedge clk);
                end
                if (finished!=3 || result[0]!==result[1] || ^result[1]===1'bx ||
                    requests[0]!=requests[1] || costs[0]==0 || costs[0]!=costs[1])
                    $fatal(1,"search d=%0d n=%0d m=%0d %h vs %h",d,n,m,result[0],result[1]);
                for (j=0;j<requests[0];j=j+1)
                    if (coords[0][j]!==coords[1][j]) $fatal(1,"fetch mismatch");
                for (j=0;j<costs[0];j=j+1) begin
                    if (trace_cost[0][j]!==trace_cost[1][j] || ^trace_cost[1][j]===1'bx)
                        $fatal(1,"SAD mismatch d=%0d n=%0d m=%0d j=%0d",d,n,m,j);
                    compares=compares+1;
                    if (mode==2 && weighted && trace_cost[1][j]!=0) bidir=bidir+1;
                end
                total=total+1;
            end
        end
        if (!bidir || !stalls) $fatal(1,"missing bi or stall coverage");
        if (!overlaps) $fatal(1,"no interpolation overlapped the preceding SAD");
        $display("PASS FME %0d searches %0d SADs %0d weighted BI nonzero %0d stalls %0d overlaps",
                 total,compares,bidir,stalls,overlaps);
        $finish;
    end
endmodule
