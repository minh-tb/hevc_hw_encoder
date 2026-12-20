`timescale 1ns / 1ps
module tb_ibc_deblock;
    reg clk=0,rst_n=0,wr=0;
    always #1 clk=~clk;
    reg [255:0] mask;
    reg [72:0] motion;
    wire [72:0] p,q;
    wire [1167:0] right,bottom;
    reg [7:0] index;
    wire [1:0] bs;
    deblock_motion_store store(.clk(clk),.rst_n(rst_n),.fill_bank(1'b0),.proc_bank(1'b0),
        .fill_done(1'b0),.release_bank(1'b0),.wr(wr),.mask(mask),.motion(motion),
        .p_idx(8'd255),.q_idx(index),.p_motion(p),.q_motion(q),.right_col(right),.bottom_row(bottom));
    boundary_strength dut(.clk(clk),.rst_n(rst_n),.in_valid(1'b1),.out_ready(1'b1),
        .is_vertical(1'b1),.is_ctu_boundary(1'b1),.is_tu_edge(1'b1),
        .p_is_intra(1'b0),.p_qp(6'd22),.p_cbf_luma(1'b0),.p_cbf_chroma(1'b0),
        .p_ref_idx_l0(p[72:69]),.p_ref_idx_l1(p[68:65]),.p_bi_pred(p[64]),
        .p_mvx_l0(p[63:48]),.p_mvy_l0(p[47:32]),.p_mvx_l1(p[31:16]),.p_mvy_l1(p[15:0]),
        .q_is_intra(1'b0),.q_qp(6'd22),.q_cbf_luma(1'b0),.q_cbf_chroma(1'b0),
        .q_ref_idx_l0(q[72:69]),.q_ref_idx_l1(q[68:65]),.q_bi_pred(q[64]),
        .q_mvx_l0(q[63:48]),.q_mvy_l0(q[47:32]),.q_mvx_l1(q[31:16]),.q_mvy_l1(q[15:0]),
        .bs_comb(bs));
    integer k;
    initial begin
        repeat(3) @(negedge clk);rst_n=1;wr=1;
        mask=256'd1<<255;
        motion={4'd9,4'd8,1'b0,-16'sd7400,48'd0};
        @(negedge clk);
        for(k=0;k<11;k=k+1) begin
            mask=256'd1<<k;
            motion={k<8?k[3:0]:4'd9,4'd8,1'b0,-16'sd7400,48'd0};
            if(k==9) motion[63:48]=-7396;
            if(k==10) motion={4'd8,4'd0,1'b0,32'd0,-16'sd7400,16'd0};
            @(negedge clk);
        end
        wr=0;
        for(k=0;k<11;k=k+1) begin
            index=k;@(negedge clk);
            if(p!=={4'd9,4'd8,1'b0,-16'sd7400,48'd0} || right[1167-:73]!==p || bottom[1167-:73]!==p ||
               bs!==(k==8?2'd0:2'd1)) $fatal(1,"identity %0d bs %d",k,bs);
        end
        $display("PASS IBC deblock full-pel difference, identical IBC, eight DPB slots, L1 and border tags");
        $finish;
    end
endmodule
