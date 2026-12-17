vlib work
if {[file exists "rtl/common/parameter_pkg.vh"]} {
    set rtl_path "rtl"
    set tb_path "tb"
} else {
    set rtl_path "../rtl"
    set tb_path "."
}
source $rtl_path/../synth/rtl_sources.tcl
vlog -sv +incdir+$hevc_root/rtl/common +incdir+$hevc_root/rtl/top \
    $hevc_root/rtl/common/parameter_pkg.vh {*}$rtl_files $tb_path/tb_axi_top/tb_hevc_encoder_axi_top.sv
vsim -c work.tb_hevc_encoder_axi_top
run -all
quit -f
