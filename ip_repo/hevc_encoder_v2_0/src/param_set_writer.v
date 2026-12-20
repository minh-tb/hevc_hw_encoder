//=============================================================================
// param_set_writer.v
// Dynamic HEVC NAL Parameter Set, AUD & Suffix SEI RBSP Writer
// Main, Main 10 and Main 12, 4:2:0, 64x64 CTU, MinCB=8, MaxCB=64
// Supports arbitrary multiple-of-8 resolutions (16..4096) + conformance crop
//=============================================================================

`timescale 1ns / 1ps

`include "parameter_pkg.vh"

module param_set_writer #(
    parameter FRAME_WIDTH  = `DEFAULT_FRAME_WIDTH,
    parameter FRAME_HEIGHT = `DEFAULT_FRAME_HEIGHT
)(
    input  wire        clk,
    input  wire        rst_n,
    input  wire [1:0]  depth_code,
    input wire [1:0] chroma_format,

    input  wire        vps_req,
    input  wire        sps_req,
    input  wire        pps_req,
    output reg         vps_done,
    output reg         sps_done,
    output reg         pps_done,

    // G-02: Access Unit Delimiter (AUD) & Decoded Picture Hash Suffix SEI
    input  wire        aud_req,
    output reg         aud_done,
    input  wire [1:0]  aud_slice_type,     // 0=B, 1=P, 2=I

    input  wire        sei_req,
    output reg         sei_done,
    input  wire [31:0] sei_hash_y,
    input  wire [31:0] sei_hash_cb,
    input  wire [31:0] sei_hash_cr,

    // G-01: Dynamic coded resolution & conformance window cropping (even luma px)
    input  wire [11:0] cfg_frame_width,
    input  wire [11:0] cfg_frame_height,
    input  wire [11:0] cfg_crop_right_px,
    input  wire [11:0] cfg_crop_bottom_px,

    // SPS options (X/Z-safe, default to v4.0 values)
    input  wire        cfg_vui_en,
    input  wire [7:0]  cfg_fps,
    input  wire [2:0]  cfg_max_th_inter,
    input  wire [2:0]  cfg_max_th_intra,
    input wire custom_list,
    output wire [9:0] sl_addr,
    input wire [7:0] sl_data,
    input  wire        cfg_scaling_list_en,
    input  wire        cfg_amp_en,
    input  wire        cfg_sao_en,
    input  wire        cfg_pcm_en,
    input  wire        cfg_ltrp_en,
    input  wire        cfg_hierarchy,cfg_multi,
    input  wire        cfg_tmvp_en,

    // PPS options (X/Z-safe, default to v4.0 values)
    input  wire        cfg_dep_slice_en,
    input  wire        cfg_sdh_en,
    input  wire [3:0]  cfg_num_ref_l0_m1,
    input  wire [3:0]  cfg_num_ref_l1_m1,
    input  wire signed [6:0] cfg_init_qp_m26,
    input  wire        cfg_ts_en,
    input  wire        cfg_rdpcm_en, cfg_ccp_en,
    input  wire        cfg_ibc_en, cfg_palette_en,
    input  wire        cfg_cu_qp_delta_en,
    input  wire [1:0]  cfg_diff_cu_qp_depth,
    input  wire signed [4:0] cfg_cb_qp_off,
    input  wire signed [4:0] cfg_cr_qp_off,
    input  wire        cfg_slice_chroma_qp_en,
    input  wire        cfg_wp_en,
    input  wire        cfg_wbp_en,
    input  wire        cfg_tq_bypass_en,
    input  wire [15:0] tile_config,
    input  wire        cfg_tiles_en,
    input  wire        cfg_wpp_en,
    input  wire        cfg_db_ctrl_en,
    input  wire signed [3:0] cfg_db_beta_offset_div2,
    input  wire signed [3:0] cfg_db_tc_offset_div2,

    output wire        rbsp_valid,
    input  wire        rbsp_ready,
    output wire [7:0]  rbsp_byte,
    output wire        rbsp_last
);

    wire mono = chroma_format == 0;
    wire full_height = chroma_format != 1;
    wire full_width = mono || chroma_format == 3;
    // Normative Main10 Resolution Check (arbitrary multiple of 8, up to 4K)
    initial begin
        if (FRAME_WIDTH < 16 || FRAME_WIDTH > 4096 || (FRAME_WIDTH % 8 != 0)) begin
            $fatal(1, "[CONFIG ERROR] FRAME_WIDTH=%0d must be a multiple of 8 in [16..4096]!", FRAME_WIDTH);
        end
        if (FRAME_HEIGHT < 16 || FRAME_HEIGHT > 4096 || (FRAME_HEIGHT % 8 != 0)) begin
            $fatal(1, "[CONFIG ERROR] FRAME_HEIGHT=%0d must be a multiple of 8 in [16..4096]!", FRAME_HEIGHT);
        end
    end

    // X/Z-safe dynamic configuration conditioning (allows partial/legacy instantiation)
    wire w_known     = (^cfg_frame_width    === 1'b0) || (^cfg_frame_width    === 1'b1);
    wire h_known     = (^cfg_frame_height   === 1'b0) || (^cfg_frame_height   === 1'b1);
    wire cr_known    = (^cfg_crop_right_px  === 1'b0) || (^cfg_crop_right_px  === 1'b1);
    wire cb_known    = (^cfg_crop_bottom_px === 1'b0) || (^cfg_crop_bottom_px === 1'b1);
    wire fps_known   = (^cfg_fps            === 1'b0) || (^cfg_fps            === 1'b1);
    wire thi_known   = (^cfg_max_th_inter   === 1'b0) || (^cfg_max_th_inter   === 1'b1);
    wire tha_known   = (^cfg_max_th_intra   === 1'b0) || (^cfg_max_th_intra   === 1'b1);
    wire r0_known    = (^cfg_num_ref_l0_m1  === 1'b0) || (^cfg_num_ref_l0_m1  === 1'b1);
    wire r1_known    = (^cfg_num_ref_l1_m1  === 1'b0) || (^cfg_num_ref_l1_m1  === 1'b1);
    wire iq_known    = (^cfg_init_qp_m26    === 1'b0) || (^cfg_init_qp_m26    === 1'b1);
    wire dqd_known   = (^cfg_diff_cu_qp_depth === 1'b0) || (^cfg_diff_cu_qp_depth === 1'b1);
    wire cbo_known   = (^cfg_cb_qp_off      === 1'b0) || (^cfg_cb_qp_off      === 1'b1);
    wire cro_known   = (^cfg_cr_qp_off      === 1'b0) || (^cfg_cr_qp_off      === 1'b1);
    wire dbb_known   = (^cfg_db_beta_offset_div2 === 1'b0) || (^cfg_db_beta_offset_div2 === 1'b1);
    wire dbt_known   = (^cfg_db_tc_offset_div2   === 1'b0) || (^cfg_db_tc_offset_div2   === 1'b1);
    wire ast_known   = (^aud_slice_type     === 1'b0) || (^aud_slice_type     === 1'b1);
    wire shy_known   = (^sei_hash_y         === 1'b0) || (^sei_hash_y         === 1'b1);
    wire shcb_known  = (^sei_hash_cb        === 1'b0) || (^sei_hash_cb        === 1'b1);
    wire shcr_known  = (^sei_hash_cr        === 1'b0) || (^sei_hash_cr        === 1'b1);

    wire [11:0] eff_w        = (w_known && (cfg_frame_width != 12'd0))  ? cfg_frame_width  : FRAME_WIDTH[11:0];
    wire [11:0] eff_h        = (h_known && (cfg_frame_height != 12'd0)) ? cfg_frame_height : FRAME_HEIGHT[11:0];
    wire [11:0] eff_crop_r   = cr_known ? cfg_crop_right_px  : 12'd0;
    wire [11:0] eff_crop_b   = cb_known ? cfg_crop_bottom_px : 12'd0;
    wire        eff_conf_win = (eff_crop_r != 12'd0) || (eff_crop_b != 12'd0);

    wire        eff_vui_en   = (cfg_vui_en === 1'b1);
    wire [7:0]  eff_fps      = (fps_known && (cfg_fps != 8'd0)) ? cfg_fps : 8'd30;
    wire [2:0]  eff_th_inter = thi_known ? cfg_max_th_inter : 3'd2;
    wire [2:0]  eff_th_intra = tha_known ? cfg_max_th_intra : 3'd2;
    wire        eff_scl_en   = (cfg_scaling_list_en === 1'b1);
    wire        eff_amp_en   = (cfg_amp_en === 1'b1);
    wire        eff_sao_en   = (cfg_sao_en !== 1'b0); // default 1 when unconnected
    wire        eff_pcm_en   = (cfg_pcm_en === 1'b1);
    wire        eff_ltrp_en  = (cfg_ltrp_en === 1'b1);
    // Preserve the original Main 10 PTL, including level 0 for legacy streams.
    // Main 12 uses the range extensions profile with max_12bit, max_422,
    // max_420 and lower_bit_rate constraints. Extended precision is disabled.
    reg [3:0] bit_depth;
    always @* begin
        case (depth_code)
            2'd0: bit_depth = 4'd8;
            2'd2: bit_depth = 4'd12;
            default: bit_depth = 4'd10;
        endcase
    end
    wire [3:0] pcm_depth_m1 = bit_depth - 1'b1;
    // Annex A Table A.2. 8-bit 4:2:2 uses Main 4:2:2 10.
    // Annex A permits RDPCM in the Main 4:4:4 family even when
    // chroma_format_idc signals a subsampled or luma-only picture.
    wire rdpcm = cfg_rdpcm_en === 1'b1;
    wire ccp = (cfg_ccp_en === 1'b1) && chroma_format == 3;
    wire ibc = cfg_ibc_en === 1'b1;
    wire palette = cfg_palette_en === 1'b1;
    wire scc = ibc || palette;
    wire range_extension = rdpcm || ccp;
    // Annex A Tables A.4 and A.5. Monochrome and RDPCM require the
    // 4:4:4 family. This changes PTL constraints only, never the sample grid.
    wire screen_420 = chroma_format == 1 && !rdpcm;
    wire [7:0] sps_extensions = {range_extension,2'b00,scc,4'b0};
    wire [7:0] pps_extensions = {ccp,2'b00,scc,4'b0};
    wire rext_profile = rdpcm || full_height || bit_depth == 12;
    wire [2:0] max_depth_flags = bit_depth == 12 ? 3'b100 :
        bit_depth == 10 || (!rdpcm && chroma_format == 2) ? 3'b110 : 3'b111;
    wire [2:0] max_chroma_flags = rdpcm ? 3'b000 : mono ? 3'b111 : chroma_format == 1 ? 3'b110 :
                                  chroma_format == 2 ? 3'b100 : 3'b000;
    wire [8:0] constraints = {max_depth_flags, max_chroma_flags, 3'b001};
    wire [31:0] ptl_high = scc ? 32'h09004000 : rext_profile ? 32'h04080000 :
                           bit_depth == 8 ? 32'h01600000 : 32'h02200000;
    wire [31:0] ptl_mid = scc ? {8'b0,4'h9,max_depth_flags,
        screen_420,screen_420,1'b0,3'b001,1'b1,10'd0} :
        rext_profile ? {8'b0,4'h9,constraints,11'd0} : 32'h00900000;
    wire hierarchy=cfg_hierarchy===1'b1;
    // Annex A. At most 3/4 of MaxLumaPs allows eight DPB pictures.
    wire [7:0] eff_level_idc = (({12'd0, eff_w} * {12'd0, eff_h}) <= 24'd6684672) ? 8'd153 : 8'd180;
    wire multi = cfg_multi===1'b1;
    wire        eff_tmvp_en  = (cfg_tmvp_en === 1'b1);

    wire        eff_dep_slc  = (cfg_dep_slice_en === 1'b1);
    wire        eff_sdh_en   = (cfg_sdh_en === 1'b1);
    wire [3:0]  eff_r0_m1    = r0_known  ? cfg_num_ref_l0_m1    : 4'd0;
    wire [3:0]  eff_r1_m1    = r1_known  ? cfg_num_ref_l1_m1    : 4'd0;
    wire signed [6:0] eff_init_qp_m26 = iq_known ? cfg_init_qp_m26 : 7'sd0;
    wire        eff_ts_en    = (cfg_ts_en === 1'b1);
    wire        eff_cqd_en   = (cfg_cu_qp_delta_en === 1'b1);
    wire [1:0]  eff_dq_depth = dqd_known ? cfg_diff_cu_qp_depth : 2'd0;
    wire signed [4:0] eff_cb_off = !mono && cbo_known ? cfg_cb_qp_off    : 5'sd0;
    wire signed [4:0] eff_cr_off     = !mono && cro_known ? cfg_cr_qp_off    : 5'sd0;
    wire              eff_slc_cqp_en = !mono && (cfg_slice_chroma_qp_en === 1'b1);
    wire              eff_wp_en      = (cfg_wp_en === 1'b1);
    wire        eff_wbp_en   = (cfg_wbp_en === 1'b1);
    wire        eff_tqb_en   = (cfg_tq_bypass_en === 1'b1);
    wire        eff_tiles_en = (cfg_tiles_en === 1'b1);
    wire        eff_wpp_en   = (cfg_wpp_en === 1'b1);
    wire        eff_db_ctrl  = (cfg_db_ctrl_en === 1'b1);
    wire signed [3:0] eff_db_beta = dbb_known ? cfg_db_beta_offset_div2 : 4'sd0;
    wire signed [3:0] eff_db_tc   = dbt_known ? cfg_db_tc_offset_div2   : 4'sd0;

    wire [1:0]  eff_aud_st   = ast_known  ? aud_slice_type : 2'd2;
    wire [31:0] eff_hash_y   = shy_known  ? sei_hash_y     : 32'd0;
    wire [31:0] eff_hash_cb  = shcb_known ? sei_hash_cb    : 32'd0;
    wire [31:0] eff_hash_cr  = shcr_known ? sei_hash_cr    : 32'd0;

    // Bit-packer interface
    localparam [1:0] CMD_BITS  = 2'd0;
    localparam [1:0] CMD_UE    = 2'd1;
    localparam [1:0] CMD_SE    = 2'd2;
    localparam [1:0] CMD_ALIGN = 2'd3;

    reg         bp_init;
    reg         bp_cmd_valid;
    wire        bp_cmd_ready;
    reg  [1:0]  bp_cmd_type;
    reg  [31:0] bp_cmd_val;
    reg  [5:0]  bp_cmd_nbits;
    wire        bp_packer_idle;

    rbsp_bit_packer u_psw_bp (
        .clk           (clk),
        .rst_n         (rst_n),
        .init          (bp_init),
        .cmd_valid     (bp_cmd_valid),
        .cmd_ready     (bp_cmd_ready),
        .cmd_type      (bp_cmd_type),
        .cmd_val       (bp_cmd_val),
        .cmd_nbits     (bp_cmd_nbits),
        .cmd_emit_last (1'b0), // nal_writer relies on nal_end from slice_controller
        .rbsp_valid    (rbsp_valid),
        .rbsp_ready    (rbsp_ready),
        .rbsp_byte     (rbsp_byte),
        .rbsp_last     (rbsp_last),
        .packer_idle   (bp_packer_idle)
    );

    // Sequencer FSM
    localparam [2:0]
        S_IDLE       = 3'd0,
        S_VPS        = 3'd1,
        S_SPS        = 3'd2,
        S_PPS        = 3'd3,
        S_AUD        = 3'd4,
        S_SEI        = 3'd5,
        S_WAIT_DRAIN = 3'd6;

    reg [2:0] state;
    reg [2:0] active_req; // 0=VPS, 1=SPS, 2=PPS, 3=AUD, 4=SEI
    reg [5:0] step;
    wire custom=custom_list===1'b1 && eff_scl_en;
    reg [1:0] sl_size;
    reg [2:0] matrix_id,sl_x,sl_y;
    reg [7:0] sl_prev;
    wire [2:0] sl_last=sl_size==0 ? 3 : 7;
    wire sl_end=sl_x==sl_last && sl_y==sl_last;
    wire [2:0] matrix_last=sl_size==3 ? 3 : 5;
    wire [9:0] sl_base=sl_size==0 ? 16*matrix_id :
                       sl_size==1 ? 96+64*matrix_id :
                       sl_size==2 ? 480+64*matrix_id : 864+(matrix_id==3 ? 64 : 0);
    assign sl_addr=step==18 ? (sl_size==2 ? 992+matrix_id : 998+(matrix_id==3)) :
                   sl_base+sl_y*(sl_size==0 ? 4 : 8)+sl_x;
    wire signed [7:0] sl_delta=sl_data-sl_prev;
    // Diagonal scan within the signalled 4x4/8x8 matrix. Advance only on
    // acceptance so a full byte packer cannot skip a coefficient.
    always @(posedge clk) begin
        if (state!=S_PPS || step==14) begin
            sl_size<=0; matrix_id<=0; sl_x<=0; sl_y<=0; sl_prev<=8;
        end else if (bp_cmd_valid && bp_cmd_ready) begin
            if (step==17) sl_prev<=8;
            if (step==18) sl_prev<=sl_data;
            if (step==19) begin
                sl_prev<=sl_data;
                if (sl_end) begin
                    sl_x<=0; sl_y<=0;
                    if (matrix_id==matrix_last) begin
                        sl_size<=sl_size+1'b1; matrix_id<=0;
                    end else matrix_id<=matrix_id+(sl_size==3 ? 3 : 1);
                end else if (sl_y==0 && sl_x<sl_last) begin
                    sl_x<=0; sl_y<=sl_x+1'b1;
                end else if (sl_x==sl_last) begin
                    sl_x<=sl_y+1'b1; sl_y<=sl_last;
                end else begin sl_x<=sl_x+1'b1; sl_y<=sl_y-1'b1; end
            end
        end
    end

    // Next-step combinational command generator
    reg        step_last;
    reg [1:0]  next_cmd_type;
    reg [31:0] next_cmd_val;
    reg [5:0]  next_cmd_nbits;
    reg [5:0]  next_step;

    always @(*) begin
        step_last      = 1'b0;
        next_cmd_type  = CMD_BITS;
        next_cmd_val   = 32'd0;
        next_cmd_nbits = 6'd1;
        next_step      = step + 6'd1;

        case (state)
            S_VPS: begin
                case (step)
                    6'd0:  begin next_cmd_type = CMD_BITS;  next_cmd_nbits = 6'd16; next_cmd_val = hierarchy ? 16'h0C09 : 16'h0C01; end // vps_id(4)=0, base_int/avail=3, max_layers_m1(6)=0, max_sub_m1(3)=0, temp_nest(1)=1
                    6'd1:  begin next_cmd_type = CMD_BITS;  next_cmd_nbits = 6'd16; next_cmd_val = 32'hFFFF; end // vps_reserved_0xffff_16bits
                    6'd2:  begin next_cmd_type = CMD_BITS;  next_cmd_nbits = 6'd32; next_cmd_val = ptl_high; end // PTL[95:64]
                    6'd3:  begin next_cmd_type = CMD_BITS;  next_cmd_nbits = 6'd32; next_cmd_val = ptl_mid; end // PTL[63:32]
                    6'd4:  begin next_cmd_type = CMD_BITS;  next_cmd_nbits = 6'd32; next_cmd_val = (scc || rdpcm || full_height || bit_depth != 10 || hierarchy || eff_tiles_en || eff_wpp_en) ? {24'd0, eff_level_idc} : 0; end // PTL[31:0]
                    6'd5:  begin next_cmd_type = CMD_BITS;  next_cmd_nbits = hierarchy ? 17 : 1; next_cmd_val = !hierarchy; end // PTL sub-layer flags and ordering flag
                    6'd6:  begin next_cmd_type = CMD_UE;    next_cmd_val   = (hierarchy || ibc) ? 7 : multi ? 32'd2 : 32'd1; end // vps_max_dec_pic_buffering_minus1[0]
                    6'd7:  begin next_cmd_type = CMD_UE;    next_cmd_val   = hierarchy ? 4 : 0; end // vps_max_num_reorder_pics[0]
                    6'd8:  begin next_cmd_type = CMD_UE;    next_cmd_val   = 32'd0; end // vps_max_latency_increase_plus1[0]
                    6'd9:  begin next_cmd_type = CMD_BITS;  next_cmd_nbits = 6'd6;  next_cmd_val = 32'd0; end // vps_max_layer_id
                    6'd10: begin next_cmd_type = CMD_UE;    next_cmd_val   = 32'd0; end // vps_num_layer_sets_minus1
                    6'd11: begin next_cmd_type = CMD_BITS;  next_cmd_nbits = 6'd2;  next_cmd_val = 32'd0; end // timing_info=0, vps_extension=0
                    default: begin next_cmd_type = CMD_ALIGN; step_last = 1'b1; end
                endcase
            end

            S_SPS: begin
                case (step)
                    6'd0:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd8;  next_cmd_val = hierarchy ? 8'h09 : 8'h01; end // vps_id(4)=0, max_sub_m1(3)=0, temp_nest(1)=1
                    6'd1:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd32; next_cmd_val = ptl_high; end // PTL[95:64]
                    6'd2:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd32; next_cmd_val = ptl_mid; end // PTL[63:32]
                    6'd3:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd32; next_cmd_val = (scc || rdpcm || full_height || bit_depth != 10 || hierarchy || eff_tiles_en || eff_wpp_en) ? {24'd0, eff_level_idc} : 0; end // PTL[31:0]
                    6'd4:  begin next_cmd_type=CMD_BITS; next_cmd_nbits=hierarchy ? 17 : 1; next_cmd_val=1; end // sub-layer PTL flags and ue(0)
                    6'd5: begin
                        next_cmd_type = CMD_UE;
                        next_cmd_val = {30'd0, chroma_format};
                        next_step = chroma_format == 3 ? 6'd50 : 6'd6;
                    end
                    6'd50: begin // separate_colour_plane_flag
                        next_cmd_type = CMD_BITS;
                        next_cmd_nbits = 1;
                        next_cmd_val = 0;
                        next_step = 6;
                    end
                    6'd6:  begin next_cmd_type = CMD_UE;   next_cmd_val   = {20'd0, eff_w}; end // pic_width_in_luma_samples
                    6'd7:  begin next_cmd_type = CMD_UE;   next_cmd_val   = {20'd0, eff_h}; end // pic_height_in_luma_samples
                    6'd8:  begin
                        next_cmd_type  = CMD_BITS;
                        next_cmd_nbits = 6'd1;
                        next_cmd_val   = {31'd0, eff_conf_win}; // conformance_window_flag
                        next_step      = eff_conf_win ? 6'd9 : 6'd13;
                    end
                    6'd9:  begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // conf_win_left_offset
                    6'd10: begin next_cmd_type = CMD_UE;   next_cmd_val   = full_width ? {20'd0,eff_crop_r} : {21'd0,eff_crop_r[11:1]}; end // conf_win_right_offset
                    6'd11: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // conf_win_top_offset
                    6'd12: begin next_cmd_type = CMD_UE;   next_cmd_val   = full_height ? {20'd0,eff_crop_b} : {21'd0,eff_crop_b[11:1]}; end // conf_win_bottom_offset
                    6'd13: begin next_cmd_type = CMD_UE;   next_cmd_val   = bit_depth - 8; end // bit_depth_luma_minus8
                    6'd14: begin next_cmd_type = CMD_UE;   next_cmd_val   = bit_depth - 8; end // bit_depth_chroma_minus8
                    6'd15: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd4; end // log2_max_pic_order_cnt_lsb_minus4 = 4 (8-bit POC)
                    6'd16: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd1;  next_cmd_val = !hierarchy; end // infer layers 0..3 from layer 4
                    6'd17: begin next_cmd_type = CMD_UE;   next_cmd_val   = (hierarchy || ibc) ? 7 : multi ? 32'd2 : 32'd1; end // sps_max_dec_pic_buffering_minus1[0]
                    6'd18: begin next_cmd_type = CMD_UE;   next_cmd_val   = hierarchy ? 4 : 0; end // sps_max_num_reorder_pics[0]
                    6'd19: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // sps_max_latency_increase_plus1[0]
                    6'd20: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // log2_min_luma_coding_block_size_minus3 = 0 (8)
                    6'd21: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd3; end // log2_diff_max_min_luma_coding_block_size = 3 (64)
                    6'd22: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // log2_min_luma_transform_block_size_minus2 = 0 (4)
                    6'd23: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd3; end // log2_diff_max_min_luma_transform_block_size = 3 (32)
                    6'd24: begin next_cmd_type = CMD_UE;   next_cmd_val   = {29'd0, eff_th_inter}; end // max_transform_hierarchy_depth_inter
                    6'd25: begin next_cmd_type = CMD_UE;   next_cmd_val   = {29'd0, eff_th_intra}; end // max_transform_hierarchy_depth_intra
                    6'd26: begin
                        next_cmd_type  = CMD_BITS;
                        next_cmd_nbits = 6'd1;
                        next_cmd_val   = {31'd0, eff_scl_en}; // scaling_list_enabled_flag
                        next_step      = eff_scl_en ? 6'd27 : 6'd28;
                    end
                    6'd27: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd1;  next_cmd_val = 32'd0; end // sps_scaling_list_data_present_flag = 0 (default)
                    6'd28: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd3;  next_cmd_val = {29'd0, eff_amp_en, eff_sao_en, eff_pcm_en}; next_step=eff_pcm_en ? 49 : 29; end // amp, sao, pcm
                    // MinPCM=8, MaxPCM=32, PCM loop filtering disabled.
                    6'd49: begin next_cmd_type=CMD_BITS; next_cmd_nbits=13;
                        next_cmd_val={pcm_depth_m1,pcm_depth_m1,1'b1,3'b011,1'b1}; next_step=29; end
                    6'd29: begin next_cmd_type = CMD_UE;   next_cmd_val   = multi ? 0 : 1; next_step=multi ? 34 : 30; end // inline RPS for multiple references
                    6'd30: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd1; end // st_rps[0]: num_negative_pics = 1
                    6'd31: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // st_rps[0]: num_positive_pics = 0
                    6'd32: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // st_rps[0]: delta_poc_s0_minus1[0] = 0 (-1)
                    6'd33: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd1;  next_cmd_val = 32'd1; end // st_rps[0]: used_by_curr_pic_s0_flag[0] = 1
                    6'd34: begin next_cmd_type = CMD_BITS; next_cmd_nbits=eff_ltrp_en ? 4 : 3;
                        next_cmd_val={eff_ltrp_en,eff_ltrp_en,eff_tmvp_en,1'b1}; end // LT flag, optional ue(0), TMVP, smoothing
                    6'd35: begin
                        next_cmd_type  = CMD_BITS;
                        next_cmd_nbits = 6'd1;
                        next_cmd_val   = {31'd0, eff_vui_en}; // vui_parameters_present_flag
                        next_step      = eff_vui_en ? 6'd36 : 6'd47;
                    end
                    // Annex E.1.1 Basic VUI (1:1 SAR, BT.709 video_signal_type, vui_timing_info)
                    6'd36: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd9;  next_cmd_val = {1'b1, 8'd1}; end // aspect_ratio_info_present=1, aspect_ratio_idc=1 (1:1)
                    6'd37: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd1;  next_cmd_val = 32'd0; end // overscan_info_present_flag = 0
                    6'd38: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd30; next_cmd_val = {2'd0, 1'b1, 3'd5, 1'b0, 1'b1, 8'd1, 8'd1, 8'd1}; end // video_signal_type(1), fmt(5), full_range(0), colour_desc(1), BT.709(1,1,1)
                    6'd39: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd5;  next_cmd_val = 32'd0; end // chroma_loc=0, neutral_chroma=0, field_seq=0, frame_field=0, def_disp_win=0
                    6'd40: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd1;  next_cmd_val = 32'd1; end // vui_timing_info_present_flag = 1
                    6'd41: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd32; next_cmd_val = 32'd1; end // vui_num_units_in_tick = 1
                    6'd42: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd32; next_cmd_val = {24'd0, eff_fps}; end // vui_time_scale = fps
                    6'd43: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd1;  next_cmd_val = 32'd1; end // vui_poc_proportional_to_timing_flag = 1
                    6'd44: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // vui_num_ticks_poc_diff_one_minus1 = 0
                    6'd45: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd1;  next_cmd_val = 32'd0; end // vui_hrd_parameters_present_flag = 0
                    6'd46: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd1;  next_cmd_val = 32'd0; end // bitstream_restriction_flag = 0
                    6'd47: begin
                        next_cmd_type = CMD_BITS;
                        next_cmd_nbits = range_extension ? 18 : scc ? 9 : 1;
                        next_cmd_val = range_extension ?
                            {14'd0,1'b1,sps_extensions,2'd0,rdpcm,rdpcm,5'd0} :
                            scc ? {23'd0,1'b1,sps_extensions} : 32'd0;
                        next_step = scc ? 51 : 48;
                    end
                    // 7.3.2.2.3. No initial palette. MV resolution control 0
                    // preserves fractional temporal motion and normal boundary filtering.
                    6'd51: begin
                        next_cmd_type=CMD_BITS; next_cmd_nbits=2;
                        next_cmd_val={30'd0,ibc,palette}; next_step=palette ? 52 : 54;
                    end
                    6'd52,6'd53: begin next_cmd_type=CMD_UE; next_cmd_val=64; end
                    6'd54: begin next_cmd_type=CMD_BITS; next_cmd_nbits=palette ? 4 : 3; next_cmd_val=0; end
                    default: begin next_cmd_type = CMD_ALIGN; step_last = 1'b1; end
                endcase
            end

            S_PPS: begin
                case (step)
                    6'd0:  begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // pps_pic_parameter_set_id
                    6'd1:  begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // pps_seq_parameter_set_id
                    6'd2:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd7;  next_cmd_val = {25'd0, eff_dep_slc, 1'b0, 3'd0, eff_sdh_en, 1'b0}; end // dep_slice, out_flag=0, extra=0, sdh, cabac_init=0
                    6'd3:  begin next_cmd_type = CMD_UE;   next_cmd_val   = {28'd0, eff_r0_m1}; end // num_ref_idx_l0_default_active_minus1
                    6'd4:  begin next_cmd_type = CMD_UE;   next_cmd_val   = {28'd0, eff_r1_m1}; end // num_ref_idx_l1_default_active_minus1
                    6'd5:  begin next_cmd_type = CMD_SE;   next_cmd_val   = {{25{eff_init_qp_m26[6]}}, eff_init_qp_m26}; end // init_qp_minus26
                    6'd6:  begin
                        next_cmd_type  = CMD_BITS;
                        next_cmd_nbits = 6'd3;
                        next_cmd_val   = {29'd0, 1'b0, eff_ts_en, eff_cqd_en}; // constrained_intra=0, ts, cu_qp_delta_enabled
                        next_step      = eff_cqd_en ? 6'd7 : 6'd8;
                    end
                    6'd7:  begin next_cmd_type = CMD_UE;   next_cmd_val   = {30'd0, eff_dq_depth}; end // diff_cu_qp_delta_depth
                    6'd8:  begin next_cmd_type = CMD_SE;   next_cmd_val   = {{27{eff_cb_off[4]}}, eff_cb_off}; end // pps_cb_qp_offset
                    6'd9:  begin next_cmd_type = CMD_SE;   next_cmd_val   = {{27{eff_cr_off[4]}}, eff_cr_off}; end // pps_cr_qp_offset
                    6'd10: begin
                        next_cmd_type  = CMD_BITS;
                        next_cmd_nbits = 6'd8;
                        next_cmd_val   = {24'd0, eff_slc_cqp_en, eff_wp_en, eff_wbp_en, eff_tqb_en, eff_tiles_en, eff_wpp_en, 1'b1, eff_db_ctrl};
                        next_step      = eff_db_ctrl ? 6'd11 : 6'd14;
                        if(eff_tiles_en) begin
                            next_cmd_nbits=6;
                            next_cmd_val={26'd0,eff_slc_cqp_en,eff_wp_en,eff_wbp_en,eff_tqb_en,2'b10};
                            next_step=22;
                        end
                    end
                    6'd22: begin next_cmd_type=CMD_UE; next_cmd_val=tile_config[7:0]; end
                    6'd23: begin next_cmd_type=CMD_UE; next_cmd_val=tile_config[15:8]; end
                    6'd24: begin
                        // Uniform grid, filtering disabled across tile boundaries.
                        next_cmd_type=CMD_BITS; next_cmd_nbits=4; next_cmd_val={3'b101,eff_db_ctrl};
                        next_step=eff_db_ctrl ? 6'd11 : 6'd14;
                    end
                    6'd11: begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd2;  next_cmd_val = 32'b10; end // deblocking_filter_override_enabled_flag=1, pps_deblocking_filter_disabled_flag=0
                    6'd12: begin next_cmd_type = CMD_SE;   next_cmd_val   = {{28{eff_db_beta[3]}}, eff_db_beta}; end // pps_beta_offset_div2
                    6'd13: begin next_cmd_type = CMD_SE;   next_cmd_val   = {{28{eff_db_tc[3]}}, eff_db_tc}; end // pps_tc_offset_div2
                    6'd14: begin
                        next_cmd_type=CMD_BITS; next_cmd_nbits=custom ? 1 : 2;
                        // Allow explicit temporal L0 selection when currPic is present.
                        next_cmd_val=custom ? 1 : ibc; next_step=custom ? 17 : 15;
                    end
                    6'd17: begin // scaling_list_pred_mode_flag
                        next_cmd_type=CMD_BITS; next_cmd_nbits=1; next_cmd_val=1;
                        next_step=sl_size>1 ? 18 : 19;
                    end
                    6'd18: begin next_cmd_type=CMD_SE; next_cmd_val={24'd0,sl_data}-8; end
                    6'd19: begin
                        next_cmd_type=CMD_SE; next_cmd_val={{24{sl_delta[7]}},sl_delta};
                        next_step=!sl_end ? 19 : sl_size==3 && matrix_id==3 ? 20 : 17;
                    end
                    6'd20: begin // lists_modification_present_flag
                        next_cmd_type=CMD_BITS; next_cmd_nbits=1; next_cmd_val=ibc; next_step=15;
                    end
                    6'd15: begin next_cmd_type = CMD_UE;   next_cmd_val   = 32'd0; end // log2_parallel_merge_level_minus2
                    6'd16: begin
                        next_cmd_type = CMD_BITS;
                        // slice header extension off. PPS range extension sets
                        // only CCP. TS size and both SAO scales use ue(0).
                        next_cmd_nbits = !ccp ? (scc ? 10 : 2) : eff_ts_en ? 15 : 14;
                        next_cmd_val = !ccp ? (scc ? {2'b01,pps_extensions} : 0) : eff_ts_en ?
                            {2'b01,pps_extensions,1'b1,2'b10,2'b11} : {2'b01,pps_extensions,2'b10,2'b11};
                        next_step=scc ? 25 : 21;
                    end
                    6'd25: begin // 7.3.2.3.3. No ACT or PPS palette initializers.
                        next_cmd_type=CMD_BITS; next_cmd_nbits=3; next_cmd_val={29'd0,ibc,2'd0};
                    end
                    default: begin next_cmd_type = CMD_ALIGN; step_last = 1'b1; end
                endcase
            end

            S_AUD: begin
                case (step)
                    6'd0:  begin
                        next_cmd_type  = CMD_BITS;
                        next_cmd_nbits = 6'd3;
                        // Clause 7.4.3.5: pic_type 0=I, 1=P/I, 2=B/P/I (slice_type: 2=I, 1=P, 0=B)
                        next_cmd_val   = (eff_aud_st == 2'd2) ? 32'd0 :
                                         (eff_aud_st == 2'd1) ? 32'd1 : 32'd2;
                    end
                    default: begin next_cmd_type = CMD_ALIGN; step_last = 1'b1; end
                endcase
            end

            S_SEI: begin
                case (step)
                    6'd0:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd8;  next_cmd_val = 32'd132; end // payloadType = decoded_picture_hash (132)
                    6'd1:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd8;  next_cmd_val = mono ? 32'd5 : 32'd13; end // type plus one checksum per plane
                    6'd2:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd8;  next_cmd_val = 32'd2;   end // hash_type = 2 (Checksum)
                    6'd3:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd32; next_cmd_val = eff_hash_y; if (mono) next_step=6; end // Y 32-bit checksum
                    6'd4:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd32; next_cmd_val = eff_hash_cb; end // Cb 32-bit checksum
                    6'd5:  begin next_cmd_type = CMD_BITS; next_cmd_nbits = 6'd32; next_cmd_val = eff_hash_cr; end // Cr 32-bit checksum
                    default: begin next_cmd_type = CMD_ALIGN; step_last = 1'b1; end
                endcase
            end

            default: ;
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state        <= S_IDLE;
            active_req   <= 3'd0;
            step         <= 6'd0;
            bp_init      <= 1'b0;
            bp_cmd_valid <= 1'b0;
            bp_cmd_type  <= CMD_BITS;
            bp_cmd_val   <= 32'd0;
            bp_cmd_nbits <= 6'd1;
            vps_done     <= 1'b0;
            sps_done     <= 1'b0;
            pps_done     <= 1'b0;
            aud_done     <= 1'b0;
            sei_done     <= 1'b0;
        end else begin
            bp_init      <= 1'b0;
            vps_done     <= 1'b0;
            sps_done     <= 1'b0;
            pps_done     <= 1'b0;
            aud_done     <= 1'b0;
            sei_done     <= 1'b0;

            case (state)
                S_IDLE: begin
                    bp_cmd_valid <= 1'b0;
                    step         <= 6'd0;
                    if (vps_req) begin
                        active_req <= 3'd0;
                        bp_init    <= 1'b1;
                        state      <= S_VPS;
                    end else if (sps_req) begin
                        active_req <= 3'd1;
                        bp_init    <= 1'b1;
                        state      <= S_SPS;
                    end else if (pps_req) begin
                        active_req <= 3'd2;
                        bp_init    <= 1'b1;
                        state      <= S_PPS;
                    end else if (aud_req) begin
                        active_req <= 3'd3;
                        bp_init    <= 1'b1;
                        state      <= S_AUD;
                    end else if (sei_req) begin
                        active_req <= 3'd4;
                        bp_init    <= 1'b1;
                        state      <= S_SEI;
                    end
                end

                S_VPS, S_SPS, S_PPS, S_AUD, S_SEI: begin
                    if (!bp_cmd_valid) begin
                        if (!bp_init && bp_cmd_ready) begin
                            bp_cmd_valid <= 1'b1;
                            bp_cmd_type  <= next_cmd_type;
                            bp_cmd_val   <= next_cmd_val;
                            bp_cmd_nbits <= next_cmd_nbits;
                        end
                    end else if (bp_cmd_ready) begin
                        bp_cmd_valid <= 1'b0;
                        if (step_last) begin
                            state <= S_WAIT_DRAIN;
                        end else begin
                            step <= next_step;
                        end
                    end
                end

                S_WAIT_DRAIN: begin
                    bp_cmd_valid <= 1'b0;
                    if (bp_packer_idle) begin
                        case (active_req)
                            3'd0: vps_done <= 1'b1;
                            3'd1: sps_done <= 1'b1;
                            3'd2: pps_done <= 1'b1;
                            3'd3: aud_done <= 1'b1;
                            default: sei_done <= 1'b1;
                        endcase
                        state <= S_IDLE;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
