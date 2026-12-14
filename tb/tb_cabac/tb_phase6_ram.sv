// Reconstruction fanout. All ports see the previous sample on a collision.
module tb_phase6_ram;
    reg clk=0, we;
    reg [11:0] wr, rd0, rd1, rd2;
    reg [9:0] pixel;
    wire [9:0] q0,q1,q2,qc;
    reg [9:0] y[0:4095], c[0:1023];
    reg [9:0] expected0,expected1,expected2,expectedc;
    integer i;
    always #1 clk=~clk;
    ctu_sample_ram #(12) intra(clk,we,wr,pixel,rd0,q0);
    ctu_sample_ram #(12) rmd(clk,we,wr,pixel,rd1,q1);
    ctu_sample_ram #(12) flush(clk,we,wr,pixel,rd2,q2);
    ctu_sample_ram #(10) chroma(clk,we,wr[9:0],pixel,rd1[9:0],qc);
    initial begin
        // Seed every location before observing data. No power-up assumption.
        for (i=0;i<16384;i=i+1) begin
            wr=i[11:0];
            rd0=wr;
            rd1=wr+12'd23;
            rd2=~wr;
            pixel=(i*17) ^ (i>>5);
            we=i<4096 || (i%7!=0);
            expected0=y[rd0];
            expected1=y[rd1];
            expected2=y[rd2];
            expectedc=c[rd1[9:0]];
            if (we) begin
                y[wr]=pixel;
                c[wr[9:0]]=pixel;
            end
            @(negedge clk);
            if (i>=4096 && {q0,q1,q2,qc} !== {expected0,expected1,expected2,expectedc})
                $fatal(1,"Reconstruction port mismatch on transfer %0d",i);
        end
        $display("PASS 12288 simultaneous reconstruction reads, collisions and write stalls");
        $finish;
    end
endmodule
