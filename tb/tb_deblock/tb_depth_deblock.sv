// Four-lane uniform edges at maximum QP. Include both signs, clipping,
// bS=0/1/2 and transitions on either side of the strong-filter threshold.
module tb_depth_deblock;
    reg clk=0,rst_n=0,in_valid=0;
    reg [1:0] depth_code,bs;
    reg [11:0] p,q;
    wire yl,cl,yr,cr;
    wire [11:0] yp,yq,yp1,yq1,yp2,yq2,cp,cq;
    always #1 clk=!clk;
    db_filter_luma #(.PIXEL_WIDTH(12)) luma(.clk(clk),.rst_n(rst_n),.depth_code(depth_code),
        .in_valid(in_valid),.in_ready(yr),.bs(bs),.edge_qp(6'd51),
        .beta_offset_div2(4'sd0),.tc_offset_div2(4'sd0),
        .p0(p),.p1(p),.p2(p),.p3(p),.q0(q),.q1(q),.q2(q),.q3(q),
        .out_valid(yl),.out_ready(1'b1),.p0_f(yp),.q0_f(yq),
        .p1_f(yp1),.q1_f(yq1),.p2_f(yp2),.q2_f(yq2));
    db_filter_chroma #(.PIXEL_WIDTH(12)) chroma(.clk(clk),.rst_n(rst_n),.depth_code(depth_code),
        .in_valid(in_valid),.in_ready(cr),.bs(bs),.edge_qp(6'd51),.comp(2'd1),
        .pps_cb_qp_offset(5'sd7),.pps_cr_qp_offset(5'sd0),.tc_offset_div2(4'sd0),
        .p0(p),.p1(p),.q0(q),.q1(q),.out_valid(cl),.out_ready(1'b1),.p0_f(cp),.q0_f(cq));
    integer d,k,i,sc,peak,t,delta,yp_exp,yq_exp,cp_exp,cq_exp,p1,q1,p2,q2;
    integer a,b,s,ny,nc,strong_cnt,weak_cnt;
    function automatic integer clip(input integer x,limit);
        clip=x>limit ? limit : x< -limit ? -limit : x;
    endfunction
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for(d=8;d<=12;d=d+2) begin
            depth_code=(d-8)/2; sc=1<<(d-8); peak=(1<<d)-1; strong_cnt=0; weak_cnt=0;
            for(k=0;k<240;k=k+1) begin
                s=k<200 ? 2 : k%2;
                case(k%6)
                    0: begin a=peak; b=a-8*sc; end
                    1: begin a=0; b=peak; end
                    2: begin a=peak; b=a-60*sc; end
                    3: begin a=0; b=60*sc-1; end
                    default: begin a=$urandom&peak; b=$urandom&peak; end
                endcase
                p=a; q=b; bs=s;
                t=(s==2 ? 24 : 20)*sc;
                delta=(3*(b-a)+4)>>>3;
                cp_exp=s==2 ? a+clip(delta,24*sc) : a;
                cq_exp=s==2 ? b-clip(delta,24*sc) : b;
                yp_exp=a; yq_exp=b; p1=a; q1=b; p2=a; q2=b;
                if(s && (a>b ? a-b : b-a)<(5*t+1)/2) begin
                    yp_exp=(5*a+3*b+4)>>3; yq_exp=(5*b+3*a+4)>>3;
                    p1=(3*a+b+2)>>2; q1=(3*b+a+2)>>2;
                    p2=(7*a+b+4)>>3; q2=(7*b+a+4)>>3;
                    strong_cnt=strong_cnt+1;
                end else if(s) begin
                    delta=(9*(b-a)-3*(b-a)+8)>>>4;
                    if((delta<0 ? -delta : delta)<10*t) begin
                        delta=clip(delta,t); yp_exp=a+delta; yq_exp=b-delta;
                        p1=a+clip(delta>>>1,t/2); q1=b+clip((-delta)>>>1,t/2);
                    end
                    weak_cnt=weak_cnt+1;
                end
                nc=0; ny=0; i=0;
                while(ny<4 || nc<4) begin
                    in_valid=i<4;
                    @(posedge clk);
                    if(in_valid) begin
                        if(!yr || !cr) $fatal(1,"input not ready");
                        i=i+1;
                    end
                    if(cl) begin
                        nc=nc+1;
                        if(cp!==cp_exp || cq!==cq_exp)
                            $fatal(1,"chroma d=%0d k=%0d got=%0d/%0d expected=%0d/%0d",d,k,cp,cq,cp_exp,cq_exp);
                    end
                    if(yl) begin
                        ny=ny+1;
                        if(yp!==yp_exp || yq!==yq_exp || yp1!==p1 || yq1!==q1 || yp2!==p2 || yq2!==q2)
                            $fatal(1,"luma d=%0d k=%0d got=%0d/%0d %0d/%0d %0d/%0d exp=%0d/%0d %0d/%0d %0d/%0d",
                                   d,k,yp,yq,yp1,yq1,yp2,yq2,yp_exp,yq_exp,p1,q1,p2,q2);
                    end
                    @(negedge clk);
                end
            end
            if(!strong_cnt || !weak_cnt) $fatal(1,"coverage");
            $display("PASS %0d-bit deblock strong=%0d weak=%0d",d,strong_cnt,weak_cnt);
        end
        $finish;
    end
    initial #100000 $fatal(1,"timeout");
endmodule
