`timescale 1ns/1ps
// H.265 8.5.3.2.1: integer and identical motion are independent exceptions.
module tb_bipred_restriction;
    reg two_versions, block_8x8, same_picture;
    reg signed [11:0] x0,y0,x1,y1;
    wire drop_l1;
    integer k,total=0,restricted=0;
    bipred_restriction dut(.*);

    task automatic check(input reg expected);
        begin
            #1;
            if (drop_l1!==expected)
                $fatal(1,"8x8=%b two=%b same=%b (%d,%d) (%d,%d) expected %b got %b",
                       block_8x8,two_versions,same_picture,x0,y0,x1,y1,expected,drop_l1);
            total=total+1; restricted=restricted+drop_l1;
        end
    endtask
    initial begin
        // 8-bit 4:4:4 B picture at (40,48), temporal merge index 3.
        two_versions=1; block_8x8=1; same_picture=0;
        x0=-32; y0=-97; x1=32; y1=97; check(1);
        for (k=0;k<2048;k=k+1) begin
            {block_8x8,two_versions,same_picture}=k[10:8];
            x0=-512+k[1:0]; y0=64+k[3:2];
            x1=508+k[5:4]; y1=-400+k[7:6];
            check(two_versions && block_8x8 && k[3:0]!=0 && k[7:4]!=0);
            x1=x0; y1=y0;
            check(two_versions && block_8x8 && k[3:0]!=0 && !same_picture);
        end
        if (restricted!=691) $fatal(1,"restriction count %d",restricted);
        $display("PASS %0d fractional bipred pairs, %0d restricted, signed and identical motion",total,restricted);
        $finish;
    end
endmodule
