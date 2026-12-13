// Drive both elastic quantizers with common bubbles and backpressure.
// The integer reference uses direct division for the scaling-list factor.
module tb_phase5_quant_stalls;
    localparam COUNT=4096;
    reg clk=0,rst_n=0,valid=0,ready=0;
    always #5 clk=~clk;
    reg [5:0] qp;
    reg [2:0] size;
    reg [7:0] weight;
    reg intra,lists;
    reg signed [15:0] coeff,level;
    integer sent=0,received=0,stalls=0;
    wire [9:0] idx=sent%16;
    wire last=idx==15;
    wire f_ready,i_ready,f_valid,i_valid,f_last,i_last,sign_bit,cbf;
    wire [9:0] f_idx,i_idx;
    wire signed [15:0] f_result,i_result;
    wire [14:0] floor_q;
    wire [7:0] frac;
    fwd_quant #(.PREPARE_TU_SCALE(1)) fq(.clk(clk),.rst_n(rst_n),.qp(qp),.tu_comp(2'd0),.tu_size_log2(size),
        .cb_qp_offset(6'd0),.cr_qp_offset(6'd0),.is_intra(intra),.weight(weight),.scaling_en(lists),
        .in_valid(valid),.in_ready(f_ready),.in_coeff(coeff),.in_scan_idx(idx),.in_last(last),
        .out_valid(f_valid),.out_ready(ready),.out_level(f_result),.out_scan_idx(f_idx),.out_last(f_last),
        .out_cbf(cbf),.out_q_floor(floor_q),.out_frac_q8(frac),.out_sign(sign_bit));
    inv_quant #(.PREPARE_TU_SCALE(1)) iq(.clk(clk),.rst_n(rst_n),.qp(qp),.tu_comp(2'd0),.tu_size_log2(size),
        .cb_qp_offset(6'd0),.cr_qp_offset(6'd0),.weight(weight),.scaling_en(lists),
        .in_valid(valid),.in_ready(i_ready),.in_level(level),.in_scan_idx(idx),.in_last(last),
        .out_valid(i_valid),.out_ready(ready),.out_coeff(i_result),.out_scan_idx(i_idx),.out_last(i_last));
    integer mf[0:5],iqs[0:5];
    integer qbits,shift;
    longint signed prod,mag,q,inv,whole;
    reg [66:0] expected[0:COUNT-1];
    reg any_nz;
    wire [66:0] actual={f_result,i_result,f_idx,f_last,sign_bit,floor_q,frac};
    reg [67:0] held;
    reg stalled=0,accepted=0,prepare=1;
    initial begin
        mf[0]=26214; mf[1]=23302; mf[2]=20560; mf[3]=18396; mf[4]=16384; mf[5]=14564;
        iqs[0]=40; iqs[1]=45; iqs[2]=51; iqs[3]=57; iqs[4]=64; iqs[5]=72;
        repeat(3) @(negedge clk);
        rst_n=1;
        while (received<COUNT) begin
            ready=$urandom_range(0,3)!=0;
            // Prepare the new TU scale one cycle before pair zero.
            if (prepare) begin
                valid=0;
                qp=$urandom_range(0,51); size=$urandom_range(2,5);
                lists=$urandom; intra=$urandom;
                prepare=0;
            end else if (!valid || accepted) begin
                valid=sent<COUNT && $urandom_range(0,4)!=0;
                weight=$urandom_range(1,255);
                coeff=sent%128<16 ? 0 : sent%17==0 ? 16'h8000 : $urandom;
                level=$urandom_range(0,8192)-4096;
            end
            @(posedge clk);
            if (f_ready!==i_ready || f_valid!==i_valid) $fatal(1,"handshake mismatch");
            if (stalled && (!f_valid || {cbf,actual}!==held)) $fatal(1,"stalled output changed");
            stalled=f_valid && !ready;
            held={cbf,actual};
            if (stalled) stalls=stalls+1;
            if (f_valid && ready) begin
                if (received>=sent || actual!==expected[received] || {i_idx,i_last}!=={f_idx,f_last})
                    $fatal(1,"beat %d want %h got %h",received,expected[received],actual);
                any_nz=(f_idx==0 ? 0 : any_nz) || f_result!=0;
                if (f_last && cbf!==any_nz) $fatal(1,"CBF beat %d",received);
                received=received+1;
            end
            accepted=valid && f_ready;
            if (accepted) begin
                mag=coeff;
                if (mag<0) mag=-mag;
                prod=mag*(lists ? mf[qp%6]*16/weight : mf[qp%6]);
                qbits=14+(qp+12)/6+5-size;
                q=(prod+((intra ? 171 : 85)<<(qbits-9)))>>qbits;
                if (coeff<0) q=-q;
                q=q>32767 ? 32767 : q< -32768 ? -32768 : q;
                whole=prod>>qbits;
                if (whole>32767) whole=32767;
                shift=6-(5-size)-(qp+12)/6+(lists ? 4 : 0);
                inv=level;
                inv=inv*iqs[qp%6];
                if (lists) inv=inv*weight;
                if (shift>0) inv=(inv+(1<<(shift-1)))>>>shift;
                else inv=inv<<<(-shift);
                inv=inv>32767 ? 32767 : inv< -32768 ? -32768 : inv;
                expected[sent]={q[15:0],inv[15:0],idx,last,coeff[15],whole[14:0],prod[qbits-8 +: 8]};
                prepare=last;
                sent=sent+1;
            end
            @(negedge clk);
        end
        if (!stalls) $fatal(1,"No backpressure");
        $display("PASS %d quantizer pairs with %d stalled cycles",received,stalls);
        $finish;
    end
    initial #200000 $fatal(1,"pipeline timeout");
endmodule
