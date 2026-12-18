#=============================================================================
# synth_vivado.tcl
# Vivado ML / Enterprise Synthesis Script for HEVC Hardware Encoder
# Target Part: Zynq UltraScale+ (xczu7ev-ffvc1156-2-e)
# Mode: Out-of-Context (OOC) Synthesis & Timing Analysis
#=============================================================================

# Select top module (Default: SoC wrapper hevc_encoder_axi_top)
if { [info exists env(TOP_MODULE)] } {
    set top_module $env(TOP_MODULE)
} else {
    set top_module "hevc_encoder_axi_top"
}

set output_dir "synth/vivado_output"

# Default target FPGA part: Zynq UltraScale+ xczu7ev (230400 LUTs)
if { [info exists env(VIVADO_PART)] } {
    set target_part $env(VIVADO_PART)
} else {
    set target_part "xczu7ev-ffvc1156-2-e"
}

file mkdir $output_dir

puts "================================================================="
puts " Starting Vivado Synthesis for $top_module on $target_part"
puts "================================================================="

# Keep the two-thread default. A single process avoids helper startup on
# Windows hosts where a child reports Common 17-1257 during synthesis.
set synth_threads 2
if {[info exists env(HEVC_SYNTH_THREADS)]} {
    set synth_threads $env(HEVC_SYNTH_THREADS)
    if {![string is integer -strict $synth_threads] || $synth_threads < 1 || $synth_threads > 8} {
        error "HEVC_SYNTH_THREADS must be an integer from 1 to 8"
    }
}
set_param general.maxThreads $synth_threads
puts "Vivado thread limit: $synth_threads"

# 1. Create in-memory project
create_project -in_memory -part $target_part

# 2. Add header files and RTL sources
source synth/rtl_sources.tcl
read_verilog -sv $global_headers
read_verilog -sv $rtl_files

# 3. Read Timing Constraints
read_xdc "synth/hevc_encoder_top.xdc"

# 4. Run Out-of-Context Synthesis
set synth_generics {}
if { [info exists env(FRAME_WIDTH)] } {
    lappend synth_generics -generic "FRAME_WIDTH=$env(FRAME_WIDTH)"
}
if { [info exists env(FRAME_HEIGHT)] } {
    lappend synth_generics -generic "FRAME_HEIGHT=$env(FRAME_HEIGHT)"
}
puts "================================================================="
puts " Running synth_design on $top_module ($synth_generics)..."
puts "================================================================="
synth_design -top $top_module -part $target_part -mode out_of_context -include_dirs $rtl_include_dirs -verilog_define {SYNTHESIS=1} {*}$synth_generics

# 5. Export Synthesized Design Checkpoint (.dcp)
puts "================================================================="
puts " Exporting Synthesized Design Checkpoint..."
puts "================================================================="
write_checkpoint -force "$output_dir/${top_module}_synth.dcp"

# 6. Generate Comprehensive Reports
puts "================================================================="
puts " Generating Synthesis, Utilization, Timing & Power Reports..."
puts "================================================================="
report_utilization -file "$output_dir/utilization_synth.rpt" -pb "$output_dir/utilization_synth.pb"
report_utilization -hierarchical -file "$output_dir/utilization_hierarchical.rpt"
report_timing_summary -file "$output_dir/timing_summary_synth.rpt" -delay_type max -max_paths 10
report_power -file "$output_dir/power_synth.rpt"
report_methodology -file "$output_dir/methodology_synth.rpt"

puts "================================================================="
puts " Vivado Synthesis Flow Completed Successfully!"
puts " Reports saved to: $output_dir"
puts " Checkpoint: $output_dir/${top_module}_synth.dcp"
puts "================================================================="
exit 0
