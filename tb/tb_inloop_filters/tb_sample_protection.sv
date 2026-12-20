`timescale 1ns/1ps
module tb_sample_protection;
    reg clk=0,clear=0,update=0,fill_bank=0,proc_bank=0,save=0;
    reg lossless,palette;
    reg [255:0] mask;
    reg [5:0] col,db_owner,eo_owner;
    reg neighbour,above,left;
    reg [1:0] eo_region;
    wire [63:0] sao_map;
    wire db_protected,eo_protected;
    sample_protection dut(.*);
    always #5 clk=~clk;
    integer i,k,checks=0;
    task write_ctu(input integer bank,phase);
        integer p;
        begin
            fill_bank=bank; update=1;
            for(p=0;p<64;p=p+1) begin
                lossless=(p+phase)&1;
                palette=((p+phase)>>1)&1;
                mask=0; mask[(p/8)*32+(p%8)*2]=1;
                @(negedge clk);
            end
            update=0;
        end
    endtask
    task check(input integer owner,region,flags);
        begin
            neighbour=region!=3; above=region<2; left=region==0 || region==2;
            db_owner=owner; eo_owner=owner; eo_region=region; #1;
            if(db_protected!==((flags&3)!=0) ||
               (region!=3 && eo_protected!==(flags&1)) ||
               (region==3 && sao_map[owner]!==(flags&1)))
                $fatal(1,"write protection owner=%0d region=%0d flags=%0d",owner,region,flags);
            checks=checks+1;
        end
    endtask
    initial begin
        col=0; clear=1; @(negedge clk); clear=0;
        for(k=0;k<4;k=k+1) begin
            write_ctu(0,k); proc_bank=0;
            for(i=0;i<64;i=i+1) check(i,3,i+k);
            @(negedge clk); save=1; @(negedge clk); save=0;
            write_ctu(1,k+1); proc_bank=1;
            for(i=0;i<8;i=i+1) begin
                check(i,1,56+i+k);
                check(i*8,2,i*8+7+k);
            end
            @(negedge clk); save=1; @(negedge clk); save=0;
            check(0,0,63+k);
            for(i=0;i<64;i=i+1) check(i,3,i+k+1);
        end
        $display("PASS deblock/SAO protection %0d checks including Palette only, bypass and both borders",checks);
        $finish;
    end
endmodule
