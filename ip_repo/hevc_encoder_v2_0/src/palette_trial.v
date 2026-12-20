`timescale 1ns/1ps
// One frontend Palette trial. The CTU RAM returns a co-sited triple one
// cycle after orig_read. All coordinates are local to the CU. Trial inputs
// remain stable until accept. Only chosen trials publish predictor state.
// Descriptor RAMs stay owned by the CU until the syntax reader is done.
module palette_trial (
    input wire clk, rst_n, start, accept, choose, consumed,
    input wire clear, restore, save, bypass, orig_ready,
    input wire [1:0] depth_code, chroma_format,
    input wire [5:0] side, qp,
    input wire signed [5:0] cb_qp_offset, cr_qp_offset,
    output wire idle, decided, orig_read,
    output wire [4:0] orig_x, orig_y,
    input wire [9:0] orig_y_q, orig_u_q, orig_v_q,
    output wire [6:0] size, num_reused,
    output reg [7:0] pred_size,
    output wire [127:0] reused,
    output reg [10:0] run_count,
    output reg [11:0] escape_count,
    output reg [21:0] sad,
    input wire [5:0] entry_addr,
    input wire [9:0] run_addr,
    input wire [11:0] escape_addr,
    output reg [29:0] entry_data,
    output reg [16:0] run_data,
    output reg [10:0] escape_data,
    output reg out_valid, out_last,
    output reg [1:0] out_comp,
    output reg [4:0] out_x, out_y,
    output reg [9:0] out_pixel
);
    localparam [3:0] IDLE=0, READ_ORIG=1, FEED=2, INDEX=3, SORT=4,
                     FETCH=5, MAP=6, CODE=7, WAIT_LEVEL=8, WRITE=9,
                     DECIDE=10, REPLAY=11, HOLD=12;
    reg [3:0] state;
    reg [4:0] x, y, edge_pos;
    reg [1:0] plane, fmt;
    reg released;
    wire mono=fmt==0;
    wire subsampled=fmt==1;
    wire last_plane=mono || plane==2;
    wire row_end=x==edge_pos;
    wire tail=row_end && y==edge_pos;
    assign idle=state==IDLE;
    assign decided=state==DECIDE;
    assign orig_read=state==READ_ORIG && orig_ready;
    assign orig_x=x;
    assign orig_y=y;
    wire [29:0] colour=mono ? {20'd0,orig_y_q} : {orig_v_q,orig_u_q,orig_y_q};

    wire [6:0] pred_idx, local_id, mapped;
    wire [7:0] history_size;
    wire [29:0] pred_colour, new_entry;
    wire [5:0] write_idx;
    wire put, history_busy, id_valid, sorted;
    palette_predictor u_history (
        .clk(clk),.rst_n(rst_n),.clear(clear),.restore(restore),.save(save),
        .read_idx(pred_idx),.entry(pred_colour),.size(history_size),
        .put(put),.write_idx(write_idx),.new_entry(new_entry),
        .commit(decided && accept && choose),.current_size(size),.reused(reused),
        .busy(history_busy)
    );

    // A provisional ID is enough to remap all samples after the reused
    // prefix is known. Retain the source for singleton and overflow escapes.
    reg [29:0] sampled;
    (* ram_style="block" *) reg [36:0] original [0:1023];
    reg [36:0] source;
    palette_dictionary u_dictionary (
        .clk(clk),.rst_n(rst_n),.start(start && idle),
        .valid(state==FEED),.last(tail),.colour(colour),
        .luma_only(subsampled && (x[0] || y[0])),.ready(),
        .id_valid(id_valid),.local_id(local_id),.pred_size(history_size),
        .pred_idx(pred_idx),.pred_colour(pred_colour),.put(put),
        .write_idx(write_idx),.new_entry(new_entry),.size(size),
        .num_reused(num_reused),.reused(reused),
        .lookup(source[36:30]),.mapped(mapped),.done(sorted)
    );

    // 6.5.6 horizontal traverse scan with palette_transpose_flag equal to 0.
    wire [4:0] scan_x=y[0] ? edge_pos-x : x;
    wire active=plane==0 || !subsampled || (!scan_x[0] && !y[0]);
    wire [4:0] px=plane!=0 && subsampled ? {1'b0,scan_x[4:1]} : scan_x;
    wire [4:0] py=plane!=0 && subsampled ? {1'b0,y[4:1]} : y;
    reg [6:0] idx, previous;
    reg [9:0] length_m1;
    reg [9:0] original_pel, reconstructed;
    reg [11:0] target;
    wire escape=idx==size;
    wire fresh=run_count==0 || previous!=idx;
    wire [9:0] updated_length=fresh ? 10'd0 : length_m1+1'b1;
    wire [9:0] run_slot=fresh ? run_count[9:0] : run_count[9:0]-1'b1;
    wire [10:0] code_level;
    wire [9:0] code_recon;
    wire level_ready;
    palette_escape u_escape (
        .clk(clk),.rst_n(rst_n),.valid(state==CODE && escape),.bypass(bypass),
        .depth_code(depth_code),.chroma_format(fmt),.comp(plane),.qp(qp),
        .cb_qp_offset(cb_qp_offset),.cr_qp_offset(cr_qp_offset),
        .x(scan_x),.y(y),.pel(original_pel),.out_valid(level_ready),
        .level(code_level),.recon(code_recon)
    );
    wire [9:0] diff=original_pel>=code_recon ?
                    original_pel-code_recon : code_recon-original_pel;

    (* ram_style="distributed" *) reg [29:0] palette [0:63];
    (* ram_style="block" *) reg [16:0] runs [0:1023];
    (* ram_style="block" *) reg [10:0] levels [0:3071];
    (* ram_style="block" *) reg [9:0] pixels [0:3071];
    wire [29:0] selected=palette[idx[5:0]];
    wire [9:0] exact=plane==0 ? selected[9:0] :
                     plane==1 ? selected[19:10] : selected[29:20];
    always @(posedge clk) begin
        if(state==FEED) sampled<=colour;
        if(id_valid) original[{y,x}]<={local_id,sampled};
        if(state==FETCH) source<=original[{y,scan_x}];
        if(put) palette[write_idx]<=new_entry;
        if(state==CODE && plane==0) runs[run_slot]<={idx,updated_length};
        if(state==WAIT_LEVEL && level_ready) levels[escape_count]<=code_level;
        if(state==WRITE && active) pixels[target]<=reconstructed;
        entry_data<=palette[entry_addr];
        run_data<=runs[run_addr];
        escape_data<=levels[escape_addr];
        out_pixel<=pixels[{plane,y,x}];
        out_comp<=plane;
        out_x<=x;
        out_y<=y;
        out_last<=state==REPLAY && tail && last_plane;
    end

    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=IDLE;
            out_valid<=0;
            released<=0;
            plane<=0;
            fmt<=0;
            x<=0; y<=0; edge_pos<=0;
            run_count<=0; escape_count<=0; sad<=0;
        end else begin
            out_valid<=state==REPLAY;
            if(consumed) released<=1;
            case(state)
                IDLE: if(start) begin
                    fmt<=chroma_format;
                    edge_pos<=side[4:0]-1'b1;
                    x<=0; y<=0; plane<=0;
                    sad<=0; run_count<=0; escape_count<=0;
                    released<=0;
                    state<=READ_ORIG;
                end
                READ_ORIG: if(orig_ready) begin
                    pred_size<=history_size;
                    state<=FEED;
                end
                FEED: state<=INDEX;
                INDEX: if(id_valid) begin
                    x<=row_end ? 0 : x+1'b1;
                    if(row_end) y<=tail ? 0 : y+1'b1;
                    state<=tail ? SORT : READ_ORIG;
                end
                SORT: if(sorted) state<=FETCH;
                FETCH: state<=MAP;
                MAP: begin
                    idx<=mapped;
                    original_pel<=plane==0 ? source[9:0] :
                                  plane==1 ? source[19:10] : source[29:20];
                    target<={plane,py,px};
                    state<=CODE;
                end
                CODE: begin
                    if(plane==0) begin
                        previous<=idx;
                        length_m1<=updated_length;
                        if(fresh) run_count<=run_count+1'b1;
                    end
                    reconstructed<=exact;
                    state<=active && escape ? WAIT_LEVEL : WRITE;
                end
                WAIT_LEVEL: if(level_ready) begin
                    reconstructed<=code_recon;
                    escape_count<=escape_count+1'b1;
                    sad<=sad+{12'd0,diff};
                    state<=WRITE;
                end
                WRITE: begin
                    x<=row_end ? 0 : x+1'b1;
                    if(row_end) y<=tail ? 0 : y+1'b1;
                    if(tail) plane<=last_plane ? 0 : plane+1'b1;
                    state<=tail && last_plane ? DECIDE : FETCH;
                end
                DECIDE: if(accept) state<=choose ? REPLAY : IDLE;
                REPLAY: begin
                    x<=row_end ? 0 : x+1'b1;
                    if(row_end) y<=tail ? 0 : y+1'b1;
                    if(tail) begin
                        if(plane==0 && subsampled) edge_pos<={1'b0,edge_pos[4:1]};
                        if(last_plane) state<=HOLD;
                        else plane<=plane+1'b1;
                    end
                end
                HOLD: if(!history_busy && (released || consumed)) state<=IDLE;
                default: state<=IDLE;
            endcase
        end
    end
endmodule
