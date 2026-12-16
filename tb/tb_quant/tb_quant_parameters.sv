module tb_quant_parameters;
    reg [1:0] depth_code, tu_comp, chroma_format;
    reg [5:0] qp;
    reg signed [5:0] cb_qp_offset, cr_qp_offset;
    wire [3:0] sample_depth;
    wire [6:0] qp_prime;
    wire [4:0] qp_per;
    wire [2:0] qp_rem;
    quant_parameters dut(.*);

    // H.265 Table 8-10. Entries 30..57 are explicit, including the linear tail.
    function automatic integer table_qp(input integer k);
        reg [28*6-1:0] values;
        begin
            values = {6'd29,6'd30,6'd31,6'd32,6'd33,6'd33,6'd34,6'd34,
                      6'd35,6'd35,6'd36,6'd36,6'd37,6'd37,6'd38,6'd39,
                      6'd40,6'd41,6'd42,6'd43,6'd44,6'd45,6'd46,6'd47,
                      6'd48,6'd49,6'd50,6'd51};
            if (k < 30) table_qp = k;
            else table_qp = values[(57-k)*6 +: 6];
        end
    endfunction

    integer f, depth, comp, q, off, index_qp, expected, cases = 0, upper = 0;
    initial begin
        for (f=1; f<=3; f=f+1)
        for (depth=0; depth<=2; depth=depth+1)
        for (comp=0; comp<3; comp=comp+1)
        for (q=0; q<=51; q=q+1)
        for (off=-24; off<=24; off=off+1) begin
            chroma_format=f;
            depth_code=depth;
            tu_comp=comp;
            qp=q;
            cb_qp_offset=off;
            cr_qp_offset=-off;
            index_qp=q+(comp==1 ? off : -off);
            if (index_qp < -12*depth) index_qp=-12*depth;
            if (index_qp > 57) index_qp=57;
            expected=12*depth+(comp==0 ? q : f==1 ? table_qp(index_qp) : index_qp>51 ? 51 : index_qp);
            #1;
            if (sample_depth!==8+2*depth || qp_prime!==expected || qp_per!==expected/6 || qp_rem!==expected%6)
                $fatal(1,"depth=%0d comp=%0d qp=%0d offset=%0d expected %d actual %d per=%d rem=%d",
                       depth,comp,q,off,expected,qp_prime,qp_per,qp_rem);
            cases=cases+1;
            if (qp_prime>63) upper=upper+1;
        end
        if (upper==0 || cases!=68796) $fatal(1,"Coverage missing");
        $display("PASS %0d QP cases including %0d QP-prime values above 63",cases,upper);
        $finish;
    end
endmodule
