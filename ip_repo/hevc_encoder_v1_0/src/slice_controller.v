`timescale 1ns / 1ps
//=============================================================================
// slice_controller.v
// Top-Level Slice Controller (Dynamic RBSP Bit-Packer for HLS & Slice Headers)
//=============================================================================

`include "parameter_pkg.vh"
`include "hevc_interfaces.vh"

module slice_controller #(
    parameter FRAME_WIDTH  = 64,
    parameter FRAME_HEIGHT = 64
)(
    input  wire         clk,
    input  wire [1:0] depth_code,
    input wire [1:0] chroma_format,
    input  wire         rst_n,

    input  wire         frame_start,
    input  wire [15:0]  frame_poc,
    input  wire [1:0]   frame_slice_type,
    input  wire [5:0]   frame_qp,
    input  wire [2:0]   temporal_id,
    input  wire [5:0]   nal_type,
    input  wire         sao_enable,
    output reg          frame_done,

    // G-01 / G-02 Dynamic Configuration & Suffix SEI Hash Hooks (X/Z-safe)
    input  wire         cfg_aud_enable,
    input  wire         cfg_vui_enable,
    input  wire         cfg_sei_hash_enable,
    input  wire [11:0]  cfg_crop_right_px,
    input  wire [11:0]  cfg_crop_bottom_px,
    input  wire         cfg_mvd_l1_zero,
    input  wire         cfg_db_ctrl_en,
    input  wire signed [3:0] cfg_db_beta_offset_div2,
    input  wire signed [3:0] cfg_db_tc_offset_div2,
    input  wire         cfg_pcm_enable,
    input  wire         dependent_enabled,
    input  wire         wpp_enable,
    input  wire [15:0]  tile_config,
    input  wire         staged,
    output wire         play,
    input  wire [11:0]  entries,
    input  wire [4:0]   length_m1,
    output reg [11:0]   entry_index,
    input  wire [31:0]  entry_offset,
    input  wire         more_segments,
    input  wire [15:0]  next_segment_rs,
    input  wire         next_segment_dep,
    output wire         segment_restart,
    input  wire         cfg_tq_bypass_en,
    input  wire         cfg_sdh_en,
    input  wire         cfg_ts_en, cfg_rdpcm_en, cfg_ccp_en,
    input wire cfg_ibc_en, cfg_palette_en,
    input  wire         cfg_cu_qp_delta_en,
    input  wire         cfg_slice_chroma_qp_en,
    input  wire signed [4:0] cfg_pps_cb_qp_off,
    input  wire signed [4:0] cfg_pps_cr_qp_off,
    input  wire signed [4:0] cfg_slice_cb_qp_off,
    input  wire signed [4:0] cfg_slice_cr_qp_off,
    input  wire [2:0]   cfg_max_th_inter,
    input  wire [2:0]   cfg_max_th_intra,
    input  wire         cfg_amp_en,
    input wire [1:0] sl_mode,
    output wire [9:0] sl_read_addr,
    input wire [7:0] sl_read_data,
    input wire wp_p,wp_b,
    input wire [191:0] wp_table,
    input wire cfg_multi, two_refs, hierarchy,lt_enable,lt_present,lt_used,
    input wire [15:0] lt_poc,
    input wire [31:0] st_rps,
    input wire [5:0] st_length,
    input  wire         cfg_tmvp_en,
    input  wire         col_from_l0,
    input  wire         pic_hash_valid,
    input  wire [31:0]  pic_hash_y,
    input  wire [31:0]  pic_hash_cb,
    input  wire [31:0]  pic_hash_cr,

    output reg          ctu_frame_start,
    input  wire         ctu_frame_done,

    output reg          nal_start,
    output reg  [5:0]   out_nal_type,
    output reg  [2:0]   out_temporal_id,
    output reg          nal_end,
    input  wire         nal_ready,

    output wire         rbsp_valid,
    input  wire         rbsp_ready,
    output wire [7:0]   rbsp_byte,
    output wire         rbsp_last,

    // runtime resolution (X/Z/0-safe)
    input  wire [11:0]  cfg_frame_width,
    input  wire [11:0]  cfg_frame_height,
    input  wire [11:0]  cfg_total_ctus
);


    wire mono = chroma_format == 0;
    localparam SLICE_B = 2'd0;
    localparam SLICE_P = 2'd1;
    localparam SLICE_I = 2'd2;

    localparam [4:0]
        S_IDLE          = 5'd0,
        S_VPS_START     = 5'd1,
        S_VPS_SEND      = 5'd2,
        S_VPS_WAIT      = 5'd3,
        S_SPS_START     = 5'd4,
        S_SPS_SEND      = 5'd5,
        S_SPS_WAIT      = 5'd6,
        S_PPS_START     = 5'd7,
        S_PPS_SEND      = 5'd8,
        S_PPS_WAIT      = 5'd9,
        S_NAL_START     = 5'd10,
        S_HDR_PACK      = 5'd11,
        S_HDR_SEND      = 5'd12,
        S_CTU_SCAN      = 5'd13,
        S_WAIT_NAL_END  = 5'd14,
        S_DONE          = 5'd15,
        S_AUD_START     = 5'd16,
        S_AUD_SEND      = 5'd17,
        S_AUD_WAIT      = 5'd18,
        S_SEI_WAIT_HASH = 5'd19,
        S_SEI_START     = 5'd20,
        S_SEI_SEND      = 5'd21,
        S_SEI_WAIT      = 5'd22,
        S_SEGMENT_WAIT  = 5'd23,
        S_COLLECT       = 5'd24;
    wire tiles = (|tile_config)===1'b1;
    wire framed = wpp_enable===1'b1 || tiles;

    localparam integer PIC_CTUS = ((FRAME_WIDTH+63)/64)*((FRAME_HEIGHT+63)/64);
    localparam integer ADDR_BITS = $clog2(PIC_CTUS);
`ifdef SYNTHESIS
    wire [11:0] eff_frame_w  = (cfg_frame_width  != 12'd0) ? cfg_frame_width  : FRAME_WIDTH[11:0];
    wire [11:0] eff_frame_h  = (cfg_frame_height != 12'd0) ? cfg_frame_height : FRAME_HEIGHT[11:0];
    wire [11:0] eff_pic_ctus = (cfg_total_ctus   != 12'd0) ? cfg_total_ctus   : PIC_CTUS[11:0];
`else
    wire        fw_known     = (^cfg_frame_width  === 1'b0) || (^cfg_frame_width  === 1'b1);
    wire        fh_known     = (^cfg_frame_height === 1'b0) || (^cfg_frame_height === 1'b1);
    wire        tc_known     = (^cfg_total_ctus   === 1'b0) || (^cfg_total_ctus   === 1'b1);
    wire [11:0] eff_frame_w  = (fw_known && (cfg_frame_width  != 12'd0)) ? cfg_frame_width  : FRAME_WIDTH[11:0];
    wire [11:0] eff_frame_h  = (fh_known && (cfg_frame_height != 12'd0)) ? cfg_frame_height : FRAME_HEIGHT[11:0];
    wire [11:0] eff_pic_ctus = (tc_known && (cfg_total_ctus   != 12'd0)) ? cfg_total_ctus   : PIC_CTUS[11:0];
`endif
    function automatic [5:0] ceil_log2_12;
        input [11:0] val;
        integer b;
        reg [11:0] m1;
        begin
            if (val <= 12'd1) begin
                ceil_log2_12 = 6'd0;
            end else begin
                m1 = val - 12'd1;
                ceil_log2_12 = 6'd0;
                for (b = 0; b < 12; b = b + 1)
                    if (m1[b]) ceil_log2_12 = b[5:0] + 6'd1;
            end
        end
    endfunction
    wire [5:0] eff_addr_bits = ceil_log2_12(eff_pic_ctus);
    reg [15:0] segment_rs;
    reg segment_dep;
    wire first_segment = segment_rs==0;
    wire dep_present = dependent_enabled===1'b1;
    wire continue_picture = more_segments===1'b1;

    reg [4:0] state, next_state;
    reg [2:0] wait_cnt;

    // X/Z-safe configuration conditioning (preserves legacy 22-port TBs)
    wire eff_aud_en      = (cfg_aud_enable === 1'b1);
    wire eff_vui_en      = (cfg_vui_enable === 1'b1);
    wire eff_sei_hash_en = (cfg_sei_hash_enable === 1'b1);
    wire tmvp_en = cfg_tmvp_en === 1'b1;
    wire eff_mvd_l1_zero = (cfg_mvd_l1_zero === 1'b1);
    wire eff_db_ctrl_en  = (cfg_db_ctrl_en === 1'b1);
    wire eff_sdh_en      = (cfg_sdh_en === 1'b1);
    wire eff_ts_en       = (cfg_ts_en === 1'b1);
    wire eff_cqd_en      = (cfg_cu_qp_delta_en === 1'b1);
    wire eff_slc_cqp_en  = !mono && (cfg_slice_chroma_qp_en === 1'b1);
    wire dbb_known       = (^cfg_db_beta_offset_div2 === 1'b0) || (^cfg_db_beta_offset_div2 === 1'b1);
    wire dbt_known       = (^cfg_db_tc_offset_div2   === 1'b0) || (^cfg_db_tc_offset_div2   === 1'b1);
    wire pcbo_known      = (^cfg_pps_cb_qp_off   === 1'b0) || (^cfg_pps_cb_qp_off   === 1'b1);
    wire pcro_known      = (^cfg_pps_cr_qp_off   === 1'b0) || (^cfg_pps_cr_qp_off   === 1'b1);
    wire scbo_known      = (^cfg_slice_cb_qp_off === 1'b0) || (^cfg_slice_cb_qp_off === 1'b1);
    wire scro_known      = (^cfg_slice_cr_qp_off === 1'b0) || (^cfg_slice_cr_qp_off === 1'b1);
    wire signed [3:0] eff_db_beta = dbb_known  ? cfg_db_beta_offset_div2 : 4'sd0;
    wire signed [3:0] eff_db_tc   = dbt_known  ? cfg_db_tc_offset_div2   : 4'sd0;
    wire signed [4:0] eff_pps_cb  = pcbo_known ? cfg_pps_cb_qp_off       : 5'sd0;
    wire signed [4:0] eff_pps_cr  = pcro_known ? cfg_pps_cr_qp_off       : 5'sd0;
    wire signed [4:0] eff_slc_cb  = scbo_known ? cfg_slice_cb_qp_off     : 5'sd0;
    wire signed [4:0] eff_slc_cr  = scro_known ? cfg_slice_cr_qp_off     : 5'sd0;
    wire thi_known                = (^cfg_max_th_inter === 1'b0) || (^cfg_max_th_inter === 1'b1);
    wire tha_known                = (^cfg_max_th_intra === 1'b0) || (^cfg_max_th_intra === 1'b1);
    wire [2:0] eff_max_th_inter   = thi_known ? cfg_max_th_inter : 3'd2;
    wire [2:0] eff_max_th_intra   = tha_known ? cfg_max_th_intra : 3'd2;
    wire       eff_amp_en         = (cfg_amp_en === 1'b1);
    wire eff_hash_valid  = (pic_hash_valid === 1'b1);

    // Latched frame parameters (captured at frame_start)
    reg  [1:0]  latched_slice_type;
    reg  [5:0]  latched_nal_type;
    reg  [2:0]  latched_temporal_id;
    reg  [15:0] latched_poc;
    wire [7:0] lt_msb_cycle=latched_poc[15:8]-lt_poc[15:8];
    reg  [5:0]  latched_qp;
    reg         latched_sao_enable;
    reg         latched_aud_en;
    reg         latched_sei_hash_en;
    reg         latched_mvd_l1_zero;
    reg         latched_db_ctrl_en;
    reg signed [3:0] latched_db_beta;
    reg signed [3:0] latched_db_tc;
    reg         latched_sdh_en;
    reg         latched_ts_en, latched_rdpcm_en, latched_ccp_en;
    reg latched_ibc_en, latched_palette_en;
    reg         latched_cqd_en;
    reg         latched_slc_cqp_en;
    reg signed [4:0] latched_pps_cb_off;
    reg signed [4:0] latched_pps_cr_off;
    reg signed [4:0] latched_slc_cb_off;
    reg signed [4:0] latched_slc_cr_off;
    reg [2:0]        latched_max_th_inter;
    reg [2:0]        latched_max_th_intra;
    reg              latched_amp_en;

    wire is_irap = (latched_nal_type >= 6'd16) && (latched_nal_type <= 6'd23);
    wire is_idr  = (latched_nal_type == 6'd19) || (latched_nal_type == 6'd20);

    // Parameter Set / AUD / SEI Writer
    reg         psw_vps_req;
    reg         psw_sps_req;
    reg         psw_pps_req;
    reg         psw_aud_req;
    reg         psw_sei_req;
    wire        psw_vps_done;
    wire        psw_sps_done;
    wire        psw_pps_done;
    wire        psw_aud_done;
    wire        psw_sei_done;

    wire        psw_rbsp_valid;
    wire        psw_rbsp_ready;
    wire [7:0]  psw_rbsp_byte;
    wire        psw_rbsp_last;

    wire psw_sending = (state == S_VPS_SEND || state == S_SPS_SEND || state == S_PPS_SEND ||
                        state == S_AUD_SEND || state == S_SEI_SEND);
    assign psw_rbsp_ready = psw_sending ? rbsp_ready : 1'b0;

    param_set_writer #(
        .FRAME_WIDTH  (FRAME_WIDTH),
        .FRAME_HEIGHT (FRAME_HEIGHT)
    ) u_param_set_writer (
        .depth_code(depth_code),.chroma_format(chroma_format),
        .clk               (clk),
        .rst_n             (rst_n),
        .vps_req           (psw_vps_req),
        .sps_req           (psw_sps_req),
        .pps_req           (psw_pps_req),
        .vps_done          (psw_vps_done),
        .sps_done          (psw_sps_done),
        .pps_done          (psw_pps_done),
        .aud_req           (psw_aud_req),
        .aud_done          (psw_aud_done),
        .aud_slice_type    (latched_slice_type),
        .sei_req           (psw_sei_req),
        .sei_done          (psw_sei_done),
        .sei_hash_y        (pic_hash_y),
        .sei_hash_cb       (pic_hash_cb),
        .sei_hash_cr       (pic_hash_cr),
        .cfg_frame_width   (eff_frame_w),
        .cfg_frame_height  (eff_frame_h),
        .cfg_crop_right_px (cfg_crop_right_px),
        .cfg_crop_bottom_px(cfg_crop_bottom_px),
        .cfg_vui_en        (eff_vui_en),
        .cfg_fps           (8'd30),
        .cfg_max_th_inter  (latched_max_th_inter),
        .cfg_max_th_intra  (latched_max_th_intra),
        .cfg_scaling_list_en(sl_mode==1 || sl_mode==2),
        .custom_list(sl_mode==2),.sl_addr(sl_read_addr),.sl_data(sl_read_data),
        .cfg_amp_en        (latched_amp_en),
        .cfg_sao_en        (1'b1),
        .cfg_pcm_en        (cfg_pcm_enable),
        .cfg_ltrp_en       (lt_enable),
        .cfg_hierarchy     (hierarchy),
        .cfg_multi         (cfg_multi),
        .cfg_tmvp_en       (tmvp_en),
        .cfg_dep_slice_en  (dep_present),
        .cfg_sdh_en        (latched_sdh_en),
        .cfg_num_ref_l0_m1 (4'd0),
        .cfg_num_ref_l1_m1 (4'd0),
        .cfg_init_qp_m26   (7'sd0),
        .cfg_ts_en         (latched_ts_en),
        .cfg_rdpcm_en      (latched_rdpcm_en),
        .cfg_ccp_en        (latched_ccp_en),
        .cfg_ibc_en(latched_ibc_en), .cfg_palette_en(latched_palette_en),
        .cfg_cu_qp_delta_en(latched_cqd_en),
        .cfg_diff_cu_qp_depth(2'd0),
        .cfg_cb_qp_off     (latched_pps_cb_off),
        .cfg_cr_qp_off     (latched_pps_cr_off),
        .cfg_slice_chroma_qp_en(latched_slc_cqp_en),
        .cfg_wp_en         (wp_p),
        .cfg_wbp_en        (wp_b),
        .cfg_tq_bypass_en  (cfg_tq_bypass_en),
        .cfg_tiles_en      (tiles),
        .tile_config       (tile_config),
        .cfg_wpp_en        (wpp_enable),
        .cfg_db_ctrl_en    (latched_db_ctrl_en),
        .cfg_db_beta_offset_div2(latched_db_beta),
        .cfg_db_tc_offset_div2  (latched_db_tc),
        .rbsp_valid        (psw_rbsp_valid),
        .rbsp_ready        (psw_rbsp_ready),
        .rbsp_byte         (psw_rbsp_byte),
        .rbsp_last         (psw_rbsp_last)
    );

    // Dynamic Slice Segment Header Bit-Packer (Clause 7.3.6.1)
    localparam [1:0] CMD_BITS  = 2'd0;
    localparam [1:0] CMD_UE    = 2'd1;
    localparam [1:0] CMD_SE    = 2'd2;
    localparam [1:0] CMD_ALIGN = 2'd3;

    reg         hdr_bp_init;
    reg         hdr_bp_cmd_valid;
    wire        hdr_bp_cmd_ready;
    reg  [1:0]  hdr_bp_cmd_type;
    reg  [31:0] hdr_bp_cmd_val;
    reg  [5:0]  hdr_bp_cmd_nbits;
    wire        hdr_rbsp_valid;
    wire        hdr_rbsp_ready = (state == S_HDR_SEND) ? rbsp_ready : 1'b0;
    wire [7:0]  hdr_rbsp_byte;
    wire        hdr_rbsp_last;
    wire        hdr_packer_idle;

    rbsp_bit_packer u_hdr_bp (
        .clk           (clk),
        .rst_n         (rst_n),
        .init          (hdr_bp_init),
        .cmd_valid     (hdr_bp_cmd_valid),
        .cmd_ready     (hdr_bp_cmd_ready),
        .cmd_type      (hdr_bp_cmd_type),
        .cmd_val       (hdr_bp_cmd_val),
        .cmd_nbits     (hdr_bp_cmd_nbits),
        .cmd_emit_last (1'b0), // Slice NAL continues with CABAC payload
        .rbsp_valid    (hdr_rbsp_valid),
        .rbsp_ready    (hdr_rbsp_ready),
        .rbsp_byte     (hdr_rbsp_byte),
        .rbsp_last     (hdr_rbsp_last),
        .packer_idle   (hdr_packer_idle)
    );

    wire weighted=(latched_slice_type==SLICE_P && wp_p===1'b1) ||
                  (latched_slice_type==SLICE_B && wp_b===1'b1);
    reg [1:0] wp_idx;
    reg [2:0] wp_field;
    wire [15:0] tap=wp_table[48*wp_idx+16*wp_field[2:1] +: 16];
    wire signed [31:0] gain_delta=$signed({1'b0,tap[7:0]})-64;
    // Invert 7-57 for the transmitted chroma delta. Denom=6 gives
    // (128*w)>>6 = 2*w. The decoded offset is already clipped to 8 bits.
    wire signed [31:0] syntax_offset=$signed(tap[15:8])+(wp_field>1 ? 2*gain_delta : 0);
    wire wp_last_ref=wp_idx[0] || !two_refs;
    wire wp_more_lists=latched_slice_type==SLICE_B && !wp_idx[1];
    reg [4:0] hdr_step;
    reg       hdr_pack_done;
    assign segment_restart = !first_segment && (framed ? state==S_NAL_START :
                             state==S_HDR_SEND && hdr_pack_done && hdr_packer_idle);
    assign play = framed && state==S_CTU_SCAN;
    reg       hdr_step_last;
    reg [1:0] hdr_next_type;
    reg [31:0] hdr_next_val;
    reg [5:0] hdr_next_nbits;
    reg [4:0] hdr_next_step;

    wire signed [6:0] slice_qp_delta = $signed({1'b0, latched_qp}) - 7'sd26;

    always @(*) begin
        hdr_step_last  = 1'b0;
        hdr_next_type  = CMD_BITS;
        hdr_next_val   = 32'd0;
        hdr_next_nbits = 6'd1;
        hdr_next_step  = hdr_step + 5'd1;

        case (hdr_step)
            5'd0: begin // first_slice_segment_in_pic_flag (+ optional no_output_of_prior_pics_flag = 0)
                hdr_next_type  = CMD_BITS;
                hdr_next_nbits = is_irap ? 6'd2 : 6'd1;
                hdr_next_val   = is_irap ? {30'd0,first_segment,1'b0} : {31'd0,first_segment};
            end
            5'd1: begin // slice_pic_parameter_set_id = 0
                hdr_next_type = CMD_UE;
                hdr_next_val  = 32'd0;
                if (!first_segment) hdr_next_step=5'd25;
            end
            5'd25: begin
                // Fixed u(v) raster address, optionally preceded by the dependent flag.
                hdr_next_nbits = eff_addr_bits + {5'd0, dep_present};
                hdr_next_val = {16'd0,segment_rs} | ({31'd0,segment_dep} << eff_addr_bits);
                hdr_next_step = segment_dep ? (framed ? 5'd26 : 5'd15) : 5'd2;
            end
            5'd2: begin // slice_type (0=B, 1=P, 2=I)
                hdr_next_type = CMD_UE;
                hdr_next_val  = {30'd0, latched_slice_type};
                hdr_next_step = is_idr ? 5'd5 : 5'd3;
            end
            5'd3: begin // slice_pic_order_cnt_lsb (8-bit, non-IDR)
                hdr_next_type  = CMD_BITS;
                hdr_next_nbits = 6'd8;
                hdr_next_val   = {24'd0, latched_poc[7:0]};
            end
            5'd4: begin // SPS RPS selection followed by slice_temporal_mvp_enabled_flag
                hdr_next_type = CMD_BITS;
                hdr_next_nbits = tmvp_en ? 6'd2 : 6'd1;
                hdr_next_val = tmvp_en ? 32'd3 : 32'd1;
                if (hierarchy) begin
                    hdr_next_nbits=st_length;
                    hdr_next_val=st_rps;
                    hdr_next_step=lt_enable ? 18 : tmvp_en ? 16 : 5;
                end else if (cfg_multi) begin
                    // st_sps_flag=0, ue(num_negative), ue(0), {ue(0),used} per delta.
                    hdr_next_nbits=two_refs ? 9 : 7;
                    hdr_next_val=two_refs ? 9'b001111111 : 7'b0010111;
                    hdr_next_step=tmvp_en ? 16 : 5;
                end
            end
            5'd18: begin // num_long_term_pics, no SPS entries
                hdr_next_type=CMD_UE;
                hdr_next_val=lt_present;
                hdr_next_step=lt_present ? 19 : tmvp_en ? 16 : 5;
            end
            5'd19: begin // poc_lsb_lt, used_by_curr_pic_lt_flag, delta_poc_msb_present_flag
                hdr_next_type=CMD_BITS;
                hdr_next_nbits=10;
                hdr_next_val={lt_poc[7:0],lt_used,1'b1};
            end
            5'd20: begin // explicitly identify the anchor across POC LSB wrap
                hdr_next_type=CMD_UE;
                hdr_next_val=lt_msb_cycle;
                hdr_next_step=tmvp_en ? 16 : 5;
            end
            5'd16: begin // slice_temporal_mvp_enabled_flag
                hdr_next_type=CMD_BITS;
                hdr_next_nbits=1;
                hdr_next_val=1;
                hdr_next_step=5;
            end
            5'd5: begin // slice_sao_luma_flag, slice_sao_chroma_flag
                hdr_next_type  = CMD_BITS;
                hdr_next_nbits = mono ? 6'd1 : 6'd2;
                hdr_next_val   = {30'd0, {2{latched_sao_enable}}};
                hdr_next_step  = (latched_slice_type == SLICE_I) ? 5'd8 : 5'd6;
            end
            5'd6: begin // override, B mvd_l1_zero, B collocated_from_l0
                hdr_next_step=weighted ? 21 : 7;
                hdr_next_type = CMD_BITS;
                hdr_next_nbits = latched_slice_type==SLICE_B ? (tmvp_en ? 3 : 2) : 1;
                hdr_next_val = latched_slice_type!=SLICE_B ? 0 :
                    tmvp_en ? {30'b0,latched_mvd_l1_zero,col_from_l0} : {31'b0,latched_mvd_l1_zero};
                if (two_refs) begin
                    hdr_next_nbits=latched_slice_type!=SLICE_B ? 4 : tmvp_en ? 9 : 8;
                    hdr_next_val=latched_slice_type!=SLICE_B ? 4'b1010 :
                        tmvp_en ? {7'b1010010,latched_mvd_l1_zero,col_from_l0} :
                                  {7'b1010010,latched_mvd_l1_zero};
                    hdr_next_step=tmvp_en ? 17 : weighted ? 21 : 7;
                end
                if (latched_ibc_en) begin
                    // 8-8 and 8-9. L0 ends in currPic. L1 remains entirely
                    // temporal, including B pictures with two references.
                    if (is_idr) begin
                        hdr_next_nbits = 1;
                        hdr_next_val = 0;
                    end else begin
                        hdr_next_step = 29;
                        if (latched_slice_type==SLICE_B) begin
                            hdr_next_nbits = two_refs ? 7 : 5;
                            hdr_next_val = two_refs ? 7'b1011010 : 5'b10101;
                        end else begin
                            hdr_next_nbits = 4;
                            hdr_next_val = two_refs ? 4'b1011 : 4'b1010;
                        end
                    end
                end
            end
            5'd29: begin
                // Both list modification flags are zero. With more RPS
                // candidates than active L0 slots, 8-9 substitutes currPic.
                hdr_next_type = CMD_BITS;
                hdr_next_nbits = 1;
                hdr_next_val = 0;
                if (latched_slice_type==SLICE_B) begin
                    hdr_next_nbits = tmvp_en ? 4 : 3;
                    hdr_next_val = tmvp_en ? {30'b0,latched_mvd_l1_zero,col_from_l0} :
                                              {31'b0,latched_mvd_l1_zero};
                end
                hdr_next_step = tmvp_en && (latched_slice_type!=SLICE_B || col_from_l0 || two_refs) ?
                                17 : weighted ? 21 : 7;
            end
            5'd17: begin // collocated_ref_idx=0
                hdr_next_type=CMD_UE;
                hdr_next_val=0;
                hdr_next_step=weighted ? 21 : 7;
            end
            // 7.3.6.3. A currPic-only weighted P slice carries the denominators
            // but no luma/chroma flags or values. Otherwise two_refs counts
            // only the temporal entries in each list.
            5'd21: begin
                hdr_next_type=CMD_UE;
                hdr_next_val=6;
                hdr_next_step=!mono ? 22 : (latched_ibc_en && is_idr) ? 7 : 23;
            end
            5'd22: begin
                hdr_next_type=CMD_SE;
                hdr_next_val=0;
                hdr_next_step=(latched_ibc_en && is_idr) ? 7 : 23;
            end
            5'd23: begin // luma flags followed by chroma flags for this list
                hdr_next_type=CMD_BITS;
                hdr_next_nbits=mono ? (two_refs ? 2 : 1) : (two_refs ? 4 : 2);
                hdr_next_val=15;
            end
            5'd24: begin
                hdr_next_type=CMD_SE;
                hdr_next_val=wp_field[0] ? syntax_offset : gain_delta;
                hdr_next_step=(wp_field==(mono ? 1 : 5) && wp_last_ref) ? (wp_more_lists ? 23 : 7) : 24;
            end
            5'd7: begin // five_minus_max_num_merge_cand = 0
                hdr_next_type = CMD_UE;
                hdr_next_val  = 32'd0;
            end
            5'd8: begin // slice_qp_delta (full QP 0..51)
                hdr_next_type = CMD_SE;
                hdr_next_val  = {{25{slice_qp_delta[6]}}, slice_qp_delta};
                hdr_next_step = latched_slc_cqp_en ? 5'd13 : (latched_db_ctrl_en ? 5'd9 : 5'd12);
            end
            5'd13: begin // slice_cb_qp_offset (Clause 7.3.6.1)
                hdr_next_type = CMD_SE;
                hdr_next_val  = {{27{latched_slc_cb_off[4]}}, latched_slc_cb_off};
                hdr_next_step = 5'd14;
            end
            5'd14: begin // slice_cr_qp_offset (Clause 7.3.6.1)
                hdr_next_type = CMD_SE;
                hdr_next_val  = {{27{latched_slc_cr_off[4]}}, latched_slc_cr_off};
                hdr_next_step = latched_db_ctrl_en ? 5'd9 : 5'd12;
            end
            5'd9: begin // deblocking_filter_override_flag=1, slice_deblocking_filter_disabled_flag=0
                hdr_next_type  = CMD_BITS;
                hdr_next_nbits = 6'd2;
                hdr_next_val   = 32'b10;
            end
            5'd10: begin // slice_beta_offset_div2
                hdr_next_type = CMD_SE;
                hdr_next_val  = {{28{latched_db_beta[3]}}, latched_db_beta};
            end
            5'd11: begin // slice_tc_offset_div2
                hdr_next_type = CMD_SE;
                hdr_next_val  = {{28{latched_db_tc[3]}}, latched_db_tc};
            end
            5'd12: begin // slice_loop_filter_across_slices_enabled_flag = 0
                hdr_next_type  = CMD_BITS;
                hdr_next_nbits = 6'd1;
                hdr_next_val   = 32'd0;
                hdr_next_step  = framed ? 5'd26 : 5'd15;
            end
            5'd26: begin
                hdr_next_type=CMD_UE;
                hdr_next_val=entries;
                hdr_next_step=entries==0 ? 5'd15 : 5'd27;
            end
            5'd27: begin
                hdr_next_type=CMD_UE;
                hdr_next_val=length_m1;
            end
            5'd28: begin
                hdr_next_nbits={1'b0,length_m1}+1'b1;
                hdr_next_val=entry_offset;
                hdr_next_step=entry_index+1'b1==entries ? 5'd15 : 5'd28;
            end
            default: begin // byte_alignment()
                hdr_next_type = CMD_ALIGN;
                hdr_step_last = 1'b1;
            end
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) state <= S_IDLE;
        else        state <= next_state;
    end

    always @(*) begin
        next_state = state;
        case (state)
            S_IDLE: begin
                if (frame_start) begin
                    if (eff_aud_en)
                        next_state = S_AUD_START;
                    else if (frame_slice_type == SLICE_I)
                        next_state = S_VPS_START;
                    else
                        next_state = S_NAL_START;
                end
            end
            S_AUD_START: next_state = S_AUD_SEND;
            S_AUD_SEND:  if (psw_aud_done) next_state = S_AUD_WAIT;
            S_AUD_WAIT: begin
                if (wait_cnt == 3'd3 && nal_ready)
                    next_state = (latched_slice_type == SLICE_I || (latched_ibc_en && is_idr)) ? S_VPS_START : S_NAL_START;
            end
            S_VPS_START: next_state = S_VPS_SEND;
            S_VPS_SEND:  if (psw_vps_done) next_state = S_VPS_WAIT;
            S_VPS_WAIT:  if (wait_cnt == 3'd3 && nal_ready) next_state = S_SPS_START;
            S_SPS_START: next_state = S_SPS_SEND;
            S_SPS_SEND:  if (psw_sps_done) next_state = S_SPS_WAIT;
            S_SPS_WAIT:  if (wait_cnt == 3'd3 && nal_ready) next_state = S_PPS_START;
            S_PPS_START: next_state = S_PPS_SEND;
            S_PPS_SEND:  if (psw_pps_done) next_state = S_PPS_WAIT;
            S_PPS_WAIT:  if (wait_cnt == 3'd3 && nal_ready) next_state = S_NAL_START;
            S_NAL_START: next_state = framed ? S_COLLECT : S_HDR_PACK;
            S_COLLECT: if (staged) next_state=S_HDR_PACK;
            S_HDR_PACK:  next_state = S_HDR_SEND;
            S_HDR_SEND: begin
                if (hdr_pack_done && hdr_packer_idle)
                    next_state = S_CTU_SCAN;
            end
            S_CTU_SCAN: begin
                if (ctu_frame_done) next_state = S_WAIT_NAL_END;
            end
            S_WAIT_NAL_END: begin
                next_state = continue_picture ? S_SEGMENT_WAIT : latched_sei_hash_en ? S_SEI_WAIT_HASH : S_DONE;
            end
            S_SEGMENT_WAIT: begin
                if (wait_cnt==3 && nal_ready) next_state=S_NAL_START;
            end
            S_SEI_WAIT_HASH: begin
                if (wait_cnt == 3'd3 && nal_ready && eff_hash_valid)
                    next_state = S_SEI_START;
            end
            S_SEI_START: next_state = S_SEI_SEND;
            S_SEI_SEND:  if (psw_sei_done) next_state = S_SEI_WAIT;
            S_SEI_WAIT:  if (wait_cnt == 3'd3 && nal_ready) next_state = S_DONE;
            S_DONE:      next_state = S_IDLE;
            default:     next_state = S_IDLE;
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            frame_done          <= 1'b0;
            ctu_frame_start     <= 1'b0;
            segment_rs <= 0;
            segment_dep <= 0;
            nal_start           <= 1'b0;
            nal_end             <= 1'b0;
            out_nal_type        <= 6'd0;
            out_temporal_id     <= 3'd0;
            psw_vps_req         <= 1'b0;
            psw_sps_req         <= 1'b0;
            psw_pps_req         <= 1'b0;
            psw_aud_req         <= 1'b0;
            psw_sei_req         <= 1'b0;
            wait_cnt            <= 3'd0;
            latched_slice_type  <= SLICE_I;
            latched_nal_type    <= 6'd19;
            latched_temporal_id <= 3'd0;
            latched_poc         <= 10'd0;
            latched_qp          <= 6'd26;
            latched_sao_enable  <= 1'b0;
            latched_aud_en      <= 1'b0;
            latched_sei_hash_en <= 1'b0;
            latched_mvd_l1_zero <= 1'b0;
            latched_db_ctrl_en  <= 1'b0;
            latched_db_beta     <= 4'sd0;
            latched_db_tc       <= 4'sd0;
            latched_sdh_en      <= 1'b0;
            latched_ts_en       <= 1'b0;
            latched_rdpcm_en    <= 1'b0;
            latched_ccp_en      <= 1'b0;
            latched_ibc_en <= 0;
            latched_palette_en <= 0;
            latched_cqd_en      <= 1'b0;
            latched_slc_cqp_en  <= 1'b0;
            latched_pps_cb_off  <= 5'sd0;
            latched_pps_cr_off  <= 5'sd0;
            latched_slc_cb_off  <= 5'sd0;
            latched_slc_cr_off  <= 5'sd0;
            latched_max_th_inter<= 3'd2;
            latched_max_th_intra<= 3'd2;
            latched_amp_en      <= 1'b0;
            hdr_bp_init         <= 1'b0;
            hdr_bp_cmd_valid    <= 1'b0;
            hdr_bp_cmd_type     <= CMD_BITS;
            hdr_bp_cmd_val      <= 32'd0;
            hdr_bp_cmd_nbits    <= 6'd1;
            hdr_step            <= 5'd0;
            hdr_pack_done       <= 1'b0;
        end else begin
            frame_done       <= 1'b0;
            ctu_frame_start  <= 1'b0;
            nal_start        <= 1'b0;
            nal_end          <= 1'b0;
            psw_vps_req      <= 1'b0;
            psw_sps_req      <= 1'b0;
            psw_pps_req      <= 1'b0;
            psw_aud_req      <= 1'b0;
            psw_sei_req      <= 1'b0;
            hdr_bp_init      <= 1'b0;

            case (state)
                S_IDLE: begin
                    segment_rs <= 0;
                    segment_dep <= 0;
                    wait_cnt         <= 3'd0;
                    hdr_bp_cmd_valid <= 1'b0;
                    hdr_pack_done    <= 1'b0;
                    hdr_step         <= 5'd0;
                    if (frame_start) begin
                        // 7.4.7.1 permits an IRAP P slice with currPic as its only reference.
                        latched_slice_type <= (cfg_ibc_en === 1'b1 && frame_slice_type == SLICE_I &&
                                               (nal_type==19 || nal_type==20)) ? SLICE_P : frame_slice_type;
                        latched_nal_type    <= nal_type;
                        latched_temporal_id <= temporal_id;
                        latched_poc         <= frame_poc;
                        latched_qp          <= frame_qp;
                        latched_sao_enable  <= (sao_enable === 1'b1);
                        latched_aud_en      <= eff_aud_en;
                        latched_sei_hash_en <= eff_sei_hash_en;
                        latched_mvd_l1_zero <= eff_mvd_l1_zero;
                        latched_db_ctrl_en  <= eff_db_ctrl_en;
                        latched_db_beta     <= eff_db_beta;
                        latched_db_tc       <= eff_db_tc;
                        latched_sdh_en      <= eff_sdh_en;
                        latched_ts_en       <= eff_ts_en;
                        latched_rdpcm_en    <= cfg_rdpcm_en === 1'b1;
                latched_ccp_en      <= cfg_ccp_en === 1'b1;
                latched_ibc_en <= cfg_ibc_en === 1'b1;
                latched_palette_en <= cfg_palette_en === 1'b1;
                        latched_cqd_en      <= eff_cqd_en;
                        latched_slc_cqp_en  <= eff_slc_cqp_en;
                        latched_pps_cb_off  <= eff_pps_cb;
                        latched_pps_cr_off  <= eff_pps_cr;
                        latched_slc_cb_off  <= eff_slc_cb;
                        latched_slc_cr_off  <= eff_slc_cr;
                        latched_max_th_inter<= eff_max_th_inter;
                        latched_max_th_intra<= eff_max_th_intra;
                        latched_amp_en      <= eff_amp_en;
                    end
                end

                S_AUD_START: begin
                    wait_cnt        <= 3'd0;
                    nal_start       <= 1'b1;
                    psw_aud_req     <= 1'b1;
                    out_nal_type    <= 6'd35; // NAL_AUD_NUT
                    out_temporal_id <= latched_temporal_id;
                end

                S_AUD_SEND: begin
                    out_nal_type    <= 6'd35;
                    out_temporal_id <= latched_temporal_id;
                    if (psw_aud_done) nal_end <= 1'b1;
                end

                S_AUD_WAIT: begin
                    if (wait_cnt < 3'd3) wait_cnt <= wait_cnt + 3'd1;
                end

                S_VPS_START: begin
                    wait_cnt        <= 3'd0;
                    nal_start       <= 1'b1;
                    psw_vps_req     <= 1'b1;
                    out_nal_type    <= 6'd32; // VPS
                    out_temporal_id <= 3'd0;
                end

                S_VPS_SEND: begin
                    out_nal_type    <= 6'd32;
                    out_temporal_id <= 3'd0;
                    if (psw_vps_done) nal_end <= 1'b1;
                end

                S_VPS_WAIT: begin
                    if (wait_cnt < 3'd3) wait_cnt <= wait_cnt + 3'd1;
                end

                S_SPS_START: begin
                    wait_cnt        <= 3'd0;
                    nal_start       <= 1'b1;
                    psw_sps_req     <= 1'b1;
                    out_nal_type    <= 6'd33; // SPS
                    out_temporal_id <= 3'd0;
                end

                S_SPS_SEND: begin
                    out_nal_type    <= 6'd33;
                    out_temporal_id <= 3'd0;
                    if (psw_sps_done) nal_end <= 1'b1;
                end

                S_SPS_WAIT: begin
                    if (wait_cnt < 3'd3) wait_cnt <= wait_cnt + 3'd1;
                end

                S_PPS_START: begin
                    wait_cnt        <= 3'd0;
                    nal_start       <= 1'b1;
                    psw_pps_req     <= 1'b1;
                    out_nal_type    <= 6'd34; // PPS
                    out_temporal_id <= 3'd0;
                end

                S_PPS_SEND: begin
                    out_nal_type    <= 6'd34;
                    out_temporal_id <= 3'd0;
                    if (psw_pps_done) nal_end <= 1'b1;
                end

                S_PPS_WAIT: begin
                    if (wait_cnt < 3'd3) wait_cnt <= wait_cnt + 3'd1;
                end

                S_NAL_START: begin
                    entry_index <= 0;
                    if(framed && first_segment) ctu_frame_start<=1;
                    wait_cnt        <= 3'd0;
                    nal_start       <= 1'b1;
                    out_nal_type    <= latched_nal_type;
                    out_temporal_id <= latched_temporal_id;
                end

                S_HDR_PACK: begin
                    wp_idx<=0; wp_field<=0;
                    hdr_bp_init      <= 1'b1;
                    hdr_bp_cmd_valid <= 1'b0;
                    hdr_step         <= 5'd0;
                    hdr_pack_done    <= 1'b0;
                    out_nal_type     <= latched_nal_type;
                    out_temporal_id  <= latched_temporal_id;
                end

                S_HDR_SEND: begin
                    out_nal_type    <= latched_nal_type;
                    out_temporal_id <= latched_temporal_id;

                    if (!hdr_pack_done) begin
                        if (!hdr_bp_cmd_valid) begin
                            if (!hdr_bp_init && hdr_bp_cmd_ready) begin
                                hdr_bp_cmd_valid <= 1'b1;
                                hdr_bp_cmd_type  <= hdr_next_type;
                                hdr_bp_cmd_val   <= hdr_next_val;
                                hdr_bp_cmd_nbits <= hdr_next_nbits;
                            end
                        end else if (hdr_bp_cmd_ready) begin
                            hdr_bp_cmd_valid <= 1'b0;
                            if (hdr_step==28) entry_index<=entry_index+1'b1;
                            if (hdr_step==24) begin
                                if (wp_field==(mono ? 1 : 5)) begin
                                    wp_field<=0;
                                    wp_idx<=wp_last_ref ? 2 : wp_idx+1'b1;
                                end else wp_field<=wp_field+1'b1;
                            end
                            if (hdr_step_last)
                                hdr_pack_done <= 1'b1;
                            else
                                hdr_step <= hdr_next_step;
                        end
                    end else if (hdr_packer_idle) begin
                        ctu_frame_start <= first_segment && !framed;
                    end
                end

                S_CTU_SCAN: begin
                    out_nal_type <= latched_nal_type;
                end

                S_WAIT_NAL_END: begin
                    out_nal_type <= latched_nal_type;
                    wait_cnt     <= 3'd0;
                    if (latched_sei_hash_en || continue_picture)
                        nal_end <= 1'b1;
                    if (continue_picture) begin
                        segment_rs <= next_segment_rs;
                        segment_dep <= dep_present && next_segment_dep;
                    end
                end
                S_SEGMENT_WAIT: begin
                    if (wait_cnt<3) wait_cnt<=wait_cnt+1'b1;
                end

                S_SEI_WAIT_HASH: begin
                    if (wait_cnt < 3'd3) wait_cnt <= wait_cnt + 3'd1;
                end

                S_SEI_START: begin
                    wait_cnt        <= 3'd0;
                    nal_start       <= 1'b1;
                    psw_sei_req     <= 1'b1;
                    out_nal_type    <= 6'd40; // NAL_SUFFIX_SEI_NUT
                    out_temporal_id <= latched_temporal_id;
                end

                S_SEI_SEND: begin
                    out_nal_type    <= 6'd40;
                    out_temporal_id <= latched_temporal_id;
                    if (psw_sei_done) nal_end <= 1'b1;
                end

                S_SEI_WAIT: begin
                    if (wait_cnt < 3'd3) wait_cnt <= wait_cnt + 3'd1;
                end

                S_DONE: begin
                    if (!latched_sei_hash_en)
                        nal_end <= 1'b1;
                    frame_done   <= 1'b1;
                    out_nal_type <= latched_nal_type;
                end
            endcase
        end
    end

    assign rbsp_valid = (state == S_HDR_SEND) ? hdr_rbsp_valid :
                        psw_sending           ? psw_rbsp_valid : 1'b0;
    assign rbsp_byte  = (state == S_HDR_SEND) ? hdr_rbsp_byte  :
                        psw_sending           ? psw_rbsp_byte  : 8'd0;
    assign rbsp_last  = (state == S_HDR_SEND) ? hdr_rbsp_last  :
                        psw_sending           ? psw_rbsp_last  : 1'b0;

endmodule
