`timescale 1ns / 1ps

// segment_store.v
 // One segment at a time. Counts refer to escaped bytes on the wire,
 // while DDR holds raw RBSP so nal_writer performs escaping exactly once.
module segment_store #(
    parameter WIDTH=128, HEIGHT=128, EXTENDED_PROFILE_EN=0
)(
    input wire clk,rst_n,clear,enable,
    input wire valid,output wire ready,input wire [7:0] data,
    input wire boundary,finish,
    output reg [11:0] entries,input wire [11:0] index,
    output wire [31:0] offset,output reg [4:0] length_m1,
    output reg staged,input wire play,
    output wire out_valid,input wire out_ready,output wire [7:0] out_byte,output reg done,
    output wire awvalid,input wire awready,output wire [32:0] awaddr,
    output wire wvalid,input wire wready,output reg [255:0] wdata,
    input wire bvalid,output wire bready,
    output wire arvalid,input wire arready,output wire [32:0] araddr,
    input wire rvalid,output wire rready,input wire [255:0] rdata,
    input wire [32:0] active_stage_base, active_memory_end,
    output wire segment_overflow
);
    localparam N=((WIDTH+63)/64)*((HEIGHT+63)/64);
    localparam [32:0] BASE=33'd24*WIDTH*HEIGHT+33'd16*N*(EXTENDED_PROFILE_EN ? 32768 : 16384);
`ifdef SYNTHESIS
    wire [32:0] eff_base = (active_stage_base != 33'd0) ? active_stage_base : BASE;
`else
    wire        base_known = (^active_stage_base === 1'b0) || (^active_stage_base === 1'b1);
    wire [32:0] eff_base   = (base_known && (active_stage_base != 33'd0)) ? active_stage_base : BASE;
`endif
    localparam COLLECT=0,WRITE=1,RESP=2,WAIT_HDR=3,READ=4,RECV=5,EMIT=6;
    reg [2:0] state;
    (* ram_style = "distributed" *) reg [31:0] offsets [0:N-1];
    reg [31:0] escaped,bytes,pos;
    reg [1:0] zeros;
    reg a_sent,d_sent,closing,partial;
    reg [255:0] rd_word;
    reg [32:0] cursor;
    // A segment can use the complete picture reservation. Do not start
    // either channel of the next write once the last beat is committed.
    wire at_limit = EXTENDED_PROFILE_EN && cursor >= active_memory_end;
    assign segment_overflow = enable && state==COLLECT && !closing && valid && at_limit;
    assign ready=enable && state==COLLECT && !closing && !at_limit;
    assign offset=offsets[index];
    assign awvalid=state==WRITE && !a_sent;
    assign wvalid=state==WRITE && !d_sent;
    assign bready=state==RESP;
    assign awaddr=cursor;
    assign araddr=cursor;
    assign arvalid=state==READ;
    assign rready=state==RECV;
    assign out_valid=state==EMIT;
    assign out_byte=rd_word[7:0];
    wire epb=zeros==2 && data<=3;
    function automatic [4:0] highest;
        input [31:0] v;
        integer i;
        begin
            highest=0;
            for(i=1;i<32;i=i+1) if(v[i]) highest=i;
        end
    endfunction
    always @(posedge clk) begin
        if(!rst_n || clear) begin
            state<=COLLECT; bytes<=0; pos<=0; partial<=0;
            a_sent<=0; d_sent<=0; staged<=0; done<=0; closing<=0;
            entries<=0; length_m1<=0; zeros<=0; escaped<=0;
            cursor<=eff_base; wdata<=0;
        end else if(enable) begin
            done<=0;
            if(finish) closing<=1;
            if(boundary) begin
                offsets[entries]<=escaped-1;
                if(highest(escaped-1)>length_m1) length_m1<=highest(escaped-1);
                entries<=entries+1'b1;
                escaped<=0; zeros<=0;
            end
            case(state)
                COLLECT: begin
                    if(valid && ready) begin
                        escaped<=escaped+(epb ? 2 : 1);
                        zeros<=data!=0 ? 0 : epb ? 1 : zeros+1'b1;
                        wdata[bytes[4:0]*8+:8]<=data;
                        bytes<=bytes+1'b1;
                        partial<=bytes[4:0]!=31;
                        if(bytes[4:0]==31) state<=WRITE;
                    end else if(closing) begin
                        if (partial)
                            state<=WRITE;
                        else begin
                            staged<=1; state<=WAIT_HDR; cursor<=eff_base;
                        end
                    end
                end
                WRITE: begin
                    if(awready) a_sent<=1;
                    if(wready) d_sent<=1;
                    if((a_sent || awready) && (d_sent || wready)) state<=RESP;
                end
                RESP: if(bvalid) begin
                    a_sent<=0; d_sent<=0; partial<=0; wdata<=0; cursor<=cursor+33'd32; state<=COLLECT;
                end
                WAIT_HDR: if(play && staged) state<=READ;
                READ: if(arready) state<=RECV;
                RECV: if(rvalid) begin rd_word<=rdata; state<=EMIT; end
                EMIT: if(out_ready) begin
                    pos<=pos+1'b1;
                    rd_word<=rd_word>>8;
                    if(pos+1==bytes) begin
                        state<=WAIT_HDR; staged<=0; done<=1;
                    end else if(pos[4:0]==31) begin
                        cursor<=cursor+33'd32; state<=READ;
                    end
                end
                default: state<=COLLECT;
            endcase
        end
    end
endmodule
