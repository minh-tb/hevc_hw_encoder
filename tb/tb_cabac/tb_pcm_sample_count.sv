module tb_pcm_sample_count;
    reg [1:0] chroma_format;
    reg [2:0] log2_size;
    wire [11:0] samples;
    pcm_sample_count dut(.*);
    integer f,n,y,c;
    initial begin
        for (f=0; f<=3; f=f+1)
            for (n=3; n<=5; n=n+1) begin
                chroma_format=f;
                log2_size=n;
                y=(1<<n)*(1<<n);
                c=(f==0) ? 0 : (1<<n)/(f==3 ? 1 : 2) * ((1<<n)/(f==1 ? 2 : 1));
                #1;
                if (samples!==y+2*c)
                    $fatal(1,"Format %0d log2 %0d expected %0d got %0d",f,n,y+2*c,samples);
            end
        $display("PASS PCM count for 12 size/format combinations");
        $finish;
    end
endmodule
