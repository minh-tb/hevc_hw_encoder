`timescale 1ns/1ps
// Palette syntax after the escape-present flag (H.265 7.3.8.13).
// The encoder uses explicit horizontal traverse runs. It signals zero for
// transpose and copy-above wherever those flags are present.
module syntax_palette (
    input wire clk, rst_n, start,
    input wire [6:0] size,
    input wire [10:0] run_count,
    input wire [11:0] escape_count,
    input wire [2:0] log2_size,
    input wire ten_bit, bypass, dqp_pending, chroma_pending,
    input wire signed [6:0] delta_qp,
    output reg [9:0] run_addr,
    input wire [16:0] run_data,
    output reg [11:0] escape_addr,
    input wire [10:0] escape_data,
    input wire bin_ready,
    output wire bin_valid, bin_ep, bin_value, done,
    output wire [7:0] bin_ctx
);
    localparam [3:0] IDLE=0, NUMBER=1, INDEX_READ=2, INDEX=3, LAST_COPY=4,
        TRANSPOSE=5, DELTA=6, CHROMA=7, RUN_READ=8, COPY=9, LENGTH=10,
        NEXT_RUN=11, LEVEL_READ=12, LEVEL=13, FINISH=14;
    localparam [2:0] FL=0, TB=1, EG=2, COUNT=3, RUN=4, DQP=5, CTX=6;
    reg [3:0] state;
    reg [2:0] kind;
    reg [10:0] symbol, limit;
    reg [10:0] area, scan_pos, max_run;
    reg [5:0] side;
    reg [6:0] previous;
    reg issued, request;
    wire sent;
    wire escapes=escape_count!=0;
    wire [6:0] alphabet=size+{6'd0,escapes};
    wire [6:0] idx=run_data[16:10];
    wire [6:0] idc=(run_addr!=0 && idx>previous) ? idx-1'b1 : idx;
    wire last_run={1'b0,run_addr}+11'd1==run_count;
    wire copy_present=scan_pos>={5'd0,side} && scan_pos<area-1'b1;
    wire [3:0] levels=escapes ? LEVEL_READ : FINISH;
    wire [3:0] runs=alphabet>1 ? RUN_READ : levels;
    wire [3:0] after_delta=escapes && chroma_pending && !bypass ? CHROMA : runs;
    // Delta QP is present for pending bypass escapes too. Only the chroma
    // adjustment carries the transquant-bypass exclusion (7.3.8.14/15).
    wire [3:0] qp_start=escapes && dqp_pending ? DELTA : after_delta;
    assign done=state==FINISH;

    always @* begin
        request=1;
        kind=CTX;
        symbol=0;
        limit=0;
        case(state)
            NUMBER: begin
                kind=COUNT;
                symbol=run_count-1'b1;
                limit=11'd3+{7'd0,alphabet[6:3]};
            end
            INDEX: begin
                kind=TB;
                symbol={4'd0,idc};
                limit={4'd0,alphabet}-(run_addr==0 ? 11'd1 : 11'd2);
            end
            LAST_COPY,COPY: limit=201;
            TRANSPOSE: limit=202;
            DELTA: begin kind=DQP; symbol={4'd0,delta_qp}; end
            CHROMA: limit=208; // default adjustment, no adjustment index
            LENGTH: begin
                kind=RUN;
                symbol={1'b0,run_data[9:0]};
                limit=max_run;
            end
            LEVEL: begin
                kind=bypass ? FL : EG;
                symbol=escape_data;
                limit=bypass ? (ten_bit ? 11'd10 : 11'd8) : 11'd3;
            end
            default: request=0;
        endcase
    end
    palette_binarizer u_symbol (
        .clk(clk),.rst_n(rst_n),.start(request && !issued),
        .kind(kind),.symbol(symbol),.limit(limit),.idc(idc),
        .bin_ready(bin_ready),.bin_valid(bin_valid),.bin_ep(bin_ep),
        .bin_value(bin_value),.bin_ctx(bin_ctx),.done(sent)
    );

    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=IDLE; issued<=0; run_addr<=0; escape_addr<=0;
        end else begin
            if(sent) issued<=0;
            else if(request) issued<=1;
            case(state)
                IDLE: if(start) begin
                    area<=log2_size==5 ? 11'd1024 : log2_size==4 ? 11'd256 : 11'd64;
                    side<=6'd1<<log2_size;
                    run_addr<=0;
                    escape_addr<=0;
                    scan_pos<=0;
                    previous<=0;
                    state<=alphabet>1 ? NUMBER : qp_start;
                end
                NUMBER: if(sent) state<=INDEX_READ;
                INDEX_READ: state<=INDEX;
                INDEX: if(sent) begin
                    previous<=idx;
                    if(last_run) begin
                        run_addr<=0;
                        state<=LAST_COPY;
                    end else begin
                        run_addr<=run_addr+1'b1;
                        state<=INDEX_READ;
                    end
                end
                LAST_COPY: if(sent) state<=TRANSPOSE;
                TRANSPOSE: if(sent) state<=qp_start;
                DELTA: if(sent) state<=after_delta;
                CHROMA: if(sent) state<=runs;
                RUN_READ: begin
                    // One sample must remain for each later explicit run.
                    max_run<=area-scan_pos-(run_count-{1'b0,run_addr});
                    state<=copy_present ? COPY : last_run ? levels : LENGTH;
                end
                COPY: if(sent) state<=last_run ? levels : LENGTH;
                LENGTH: if(sent) state<=NEXT_RUN;
                NEXT_RUN: begin
                    previous<=idx;
                    scan_pos<=scan_pos+{1'b0,run_data[9:0]}+1'b1;
                    run_addr<=run_addr+1'b1;
                    state<=RUN_READ;
                end
                LEVEL_READ: state<=LEVEL;
                LEVEL: if(sent) begin
                    if(escape_addr+1'b1==escape_count) state<=FINISH;
                    else begin
                        escape_addr<=escape_addr+1'b1;
                        state<=LEVEL_READ;
                    end
                end
                default: state<=IDLE;
            endcase
        end
    end
endmodule
