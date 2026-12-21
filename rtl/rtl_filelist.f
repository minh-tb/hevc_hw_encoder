// Centralized HEVC Hardware Encoder RTL Compilation Filelist
// Canonical inventory: 3 headers (.vh) + 107 synthesizable Verilog modules (.v) = 110 files
+incdir+rtl/common

// Common definitions & arbiters
rtl/common/parameter_pkg.vh
rtl/common/hevc_interfaces.vh
rtl/common/init_tables.vh
rtl/common/axi_read_arbiter.v
rtl/common/axi_word_arbiter.v
rtl/common/hadamard_satd_4x4.v

// Entropy & bitstream generation
rtl/entropy/bin_encoder.v
rtl/entropy/cabac_enc_top.v
rtl/entropy/cabac_record_buffer.v
rtl/entropy/coeff_buffer.v
rtl/entropy/ctx_model_store.v
rtl/entropy/ctu_read_budget.v
rtl/entropy/palette_binarizer.v
rtl/entropy/syntax_palette.v
rtl/entropy/palette_header.v
rtl/entropy/param_set_writer.v
rtl/entropy/pcm_sample_count.v
rtl/entropy/pcm_output.v
rtl/entropy/range_coder.v
rtl/entropy/rbsp_bit_packer.v
rtl/entropy/segment_store.v
rtl/entropy/syntax_coeff.v
rtl/entropy/syntax_cu.v
rtl/entropy/syntax_pred.v
rtl/entropy/syntax_sao.v

// In-loop filters (Deblocking & SAO)
rtl/inloop_filters/boundary_strength.v
rtl/inloop_filters/db_filter_chroma.v
rtl/inloop_filters/db_filter_luma.v
rtl/inloop_filters/deblock_motion_store.v
rtl/inloop_filters/deblock_top.v
rtl/inloop_filters/sample_protection.v
rtl/inloop_filters/sao_band_offset.v
rtl/inloop_filters/sao_edge_offset.v
rtl/inloop_filters/sao_stats.v
rtl/inloop_filters/sao_top.v

// Input / output & frame hashing
rtl/input_output/nal_writer.v
rtl/input_output/pic_hash_calc.v

// Inter prediction & motion estimation / compensation
rtl/inter/fme_luma_filter.v
rtl/inter/fme_search.v
rtl/inter/hpel_filter_chroma.v
rtl/inter/hpel_filter_luma.v
rtl/inter/inter_pred_top.v
rtl/inter/mc_unit.v
rtl/inter/mc_window_fetch.v
rtl/inter/ibc_vector.v
rtl/inter/ibc_prediction.v
rtl/inter/ibc_amvp.v
rtl/inter/ibc_trial.v
rtl/inter/bipred_restriction.v
rtl/inter/mvp_predictor.v
rtl/inter/ref_frame_buffer.v
rtl/inter/ref_search_cache.v
rtl/inter/sad_4x4.v
rtl/inter/subpel_interpolation_core.v
rtl/inter/tz_search.v
rtl/inter/wp_estimator.v
rtl/inter/wp_blend.v

// Intra prediction & RMD
rtl/intra/intra_angular.v
rtl/intra/intra_dc.v
rtl/intra/intra_planar.v
rtl/intra/intra_pred_top.v
rtl/intra/intra_rmd.v
rtl/intra/palette_escape.v
rtl/intra/palette_predictor.v
rtl/intra/palette_dictionary.v
rtl/intra/palette_trial.v
rtl/intra/palette_cost.v
rtl/intra/ref_sample_filter.v

// Partitioning & mode decision
rtl/partition/ctu_partitioner.v
rtl/partition/ctu_raster_scan.v
rtl/partition/cu_bypass_pcm_policy.v
rtl/partition/mode_decision.v
rtl/partition/pu_cu_splitter.v
rtl/partition/rate_estimator.v
rtl/partition/tile_axis.v
rtl/partition/tile_cursor.v

// Quantization & RDOQ
rtl/quant/quant_parameters.v
rtl/quant/fwd_quant.v
rtl/quant/inv_quant.v
rtl/quant/rdoq_sdh_cg.v
rtl/quant/scaling_list_lookup.v

// Rate control
rtl/rate_control/lambda_calc.v
rtl/rate_control/rate_controller.v

// Reconstruction & frame store
rtl/recon/frame_store.v
rtl/recon/ctu_sample_ram.v
rtl/recon/ibc_surface.v
rtl/recon/ibc_directory.v
rtl/recon/ibc_probe.v
rtl/recon/recon_unit.v
rtl/recon/residual_sub.v

// Transform & transpose
rtl/transform/ccp_luma_store.v
rtl/transform/ccp_residual.v
rtl/transform/rdpcm_select.v
rtl/transform/rdpcm_skip.v
rtl/transform/rdpcm_pair.v
rtl/transform/chroma_transform_walk.v
rtl/transform/dct_top.v
rtl/transform/transform_1d_core.v
rtl/transform/transpose_ram_32x32.v

// Top-level controllers & integration
rtl/top/address_generator.v
rtl/top/decoder_inloop_filters.v
rtl/top/gop_controller.v
rtl/top/video_format_control.v
rtl/top/video_ingress.v
rtl/top/picture_memory_layout.v
rtl/top/hevc_encoder_top.v
rtl/top/slice_controller.v
rtl/top/source_reorder.v
rtl/top/hevc_encoder_axi_top.v
rtl/top/hevc_encoder_v2_axi_top.v
