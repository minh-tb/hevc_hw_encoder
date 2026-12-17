vlib work
vmap work work
source synth/rtl_sources.tcl
vlog -sv +define+DEFAULT_FRAME_WIDTH=128+DEFAULT_FRAME_HEIGHT=128 +define+CFG_15_FRAMES+CFG_SAO_ENABLE+CFG_TOTAL_FRAMES=15 +incdir+$hevc_root/rtl/common +incdir+$hevc_root/rtl/top \
    $hevc_root/rtl/common/parameter_pkg.vh {*}$rtl_files tb/tb_full_encoder/tb_b_frame_encoder.v
vsim -c -l transcript_15frames.log -voptargs=+acc work.tb_b_frame_encoder
run -all
quit -f
