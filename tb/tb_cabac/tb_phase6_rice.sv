// Independent HM xWriteCoefRemainExGolomb reference for Main10 bypass.
module tb_phase6_rice;
    syntax_coeff dut();
    integer value,k,magnitude,bits,prefix,suffix,left,base,tests;
    reg [31:0] code;
    reg [37:0] got;
    initial begin
        tests=0;
        for(value=-1023;value<=1023;value=value+1) begin
            magnitude=value<0?-value:value;
            if(dut.abs_coeff(value)!==magnitude[14:0]) $fatal(1,"abs %d",value);
            for(base=1;base<=3;base=base+1) if(magnitude>=base)
                for(k=0;k<=4;k=k+1) begin
                    left=magnitude-base;
                    prefix=0; suffix=k;
                    while(left>=(1<<suffix)) begin
                        left=left-(1<<suffix);
                        prefix=prefix+1;
                        if(prefix>3) suffix=suffix+1;
                    end
                    bits=prefix+1+suffix;
                    code=(((1<<prefix)-1)<<(1+suffix))|left;
                    got=dut.calc_rice_eg(magnitude-base,k);
                    if (got!=={bits[5:0],code}) $fatal(1,"value %d base %d k %d",value,base,k);
                    tests=tests+1;
                end
        end
        $display("PASS %0d Rice/EG comparisons over -1023..1023",tests);
        $finish;
    end
endmodule
