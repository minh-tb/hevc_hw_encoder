#=============================================================================
# package_ip.tcl
# Vivado Automated IP Packaging Script for HEVC/H.265 Hardware Video Encoder
#
# Creates IEEE 1685-2009 / IP-XACT compliant component.xml in ip_repo/
# Configures AXI4-Lite, AXI4-Stream, and AXI4 Master interfaces and XGUI.
#=============================================================================

# 1. Configuration & Part Selection
catch {set_param general.maxThreads 2}
if { [info exists env(VIVADO_PART)] } {
    set target_part $env(VIVADO_PART)
} else {
    set target_part "xczu7ev-ffvc1156-2-e"
}

source synth/ip_variant.tcl
set ip_destination $ip_repo_path
set ip_root_dir    "synth/ip_pack_tmp/package"
set temp_proj_dir "synth/ip_pack_tmp"

puts "================================================================="
puts " Packaging HEVC Hardware Encoder IP for part: $target_part"
puts " Top Module:     $top_module"
puts " Target Output:  $ip_destination"
puts "================================================================="

# Clean any existing temporary project
if {[file exists $temp_proj_dir]} {
    file delete -force $temp_proj_dir
}

# 2. Create Temporary Packaging Project
create_project -force ip_pack_tmp $temp_proj_dir -part $target_part

# 3. Add Verilog Headers
source synth/rtl_sources.tcl
add_files -norecurse $header_files
set_property file_type "Verilog Header" [get_files $header_files]

# 4. Add all design units in manifest order
add_files -norecurse $rtl_files
set_property file_type "SystemVerilog" [get_files $rtl_files]

# 5. Constraints
# Standalone OOC constraints (synth/hevc_encoder_top.xdc) are intentionally excluded
# from the packaged Block Design IP so the core cleanly inherits its clock from the parent
# Block Design (clk_wiz / Zynq PS) without conflicting create_clock (TIMING-6/7/8) or
# scoped all_outputs (Vivado 12-1765) critical warnings.

# Set project top and synthesis defines
set_property top $top_module [current_fileset]
# The headers are project sources and each consumer includes them explicitly.
# Exporting the checkout include directory would embed a machine-local dependency.
set_property verilog_define [list "SYNTHESIS=1"] [current_fileset]
update_compile_order -fileset sources_1

# 6. Assemble in the temporary project so a failed run preserves the previous IP.
file mkdir $ip_root_dir

ipx::package_project -root_dir $ip_root_dir -vendor "uit.edu.vn" -library "video" -taxonomy "/Video_&_Image_Processing" -import_files -set_current true

set core [ipx::current_core]

# IP Packager may omit uninstantiated design units. Keep the complete manifest
# in both file groups, including the standalone interpolation and SAO modules.
foreach rtl_src $rtl_files {
    set base_name [file tail $rtl_src]
    if {![file isfile "$ip_root_dir/src/$base_name"]} {
        file copy $rtl_src "$ip_root_dir/src/$base_name"
    }
    foreach fg_name {xilinx_anylanguagesynthesis xilinx_anylanguagebehavioralsimulation} {
        set fg [ipx::get_file_groups $fg_name -of_objects $core]
        if {$fg eq ""} {error "Missing IP file group $fg_name"}
        if {[ipx::get_files -quiet "src/$base_name" -of_objects $fg] eq ""} {
            set extra_f [ipx::add_file "src/$base_name" $fg]
            set_property type systemVerilogSource $extra_f
        }
    }
}

# Clean up any non-relative file references that might have been detected from root working directory
foreach fg [ipx::get_file_groups -of_objects $core] {
    foreach f [ipx::get_files -of_objects $fg] {
        set fn [get_property name $f]
        if {[string match "*hevc_hw_encoder/slice_cases.vh" $fn] || [string match "*hevc_hw_encoder/init_tables.vh" $fn]} {
            catch {ipx::remove_file $fn $fg}
        }
    }
}

# 7. Configure Core Metadata
set_property name "hevc_encoder" $core
set_property display_name "HEVC/H.265 Hardware Video Encoder" $core
set_property description "High-Performance HEVC/H.265 Hardware Video Encoder Core with AXI4-Lite CSR, AXI4-Stream Video/Bitstream, and AXI4 Master DRAM Interfaces" $core
set_property version $ip_version $core
set_property vendor_display_name "UIT" $core
set_property company_url "https://uit.edu.vn" $core

# 8. Configure Clock and Reset Bus Interfaces
set clk_intf [ipx::get_bus_interfaces clk -of_objects $core]
if {$clk_intf ne ""} {
    set busif_param [ipx::get_bus_parameters ASSOCIATED_BUSIF -of_objects $clk_intf]
    if {$busif_param eq ""} {
        set busif_param [ipx::add_bus_parameter ASSOCIATED_BUSIF $clk_intf]
    }
    set_property VALUE "s_axi_lite:s_axis_video:m_axis_bitstream:m_axi_mem" $busif_param

    set rst_param [ipx::get_bus_parameters ASSOCIATED_RESET -of_objects $clk_intf]
    if {$rst_param eq ""} {
        set rst_param [ipx::add_bus_parameter ASSOCIATED_RESET $clk_intf]
    }
    set_property VALUE "rst_n" $rst_param

    set freq_param [ipx::get_bus_parameters FREQ_HZ -of_objects $clk_intf]
    if {$freq_param eq ""} {
        set freq_param [ipx::add_bus_parameter FREQ_HZ $clk_intf]
    }
    set_property VALUE "50000000" $freq_param
}

set rst_intf [ipx::get_bus_interfaces rst_n -of_objects $core]
if {$rst_intf ne ""} {
    set pol_param [ipx::get_bus_parameters POLARITY -of_objects $rst_intf]
    if {$pol_param eq ""} {
        set pol_param [ipx::add_bus_parameter POLARITY $rst_intf]
    }
    set_property VALUE "ACTIVE_LOW" $pol_param
}

# 9. Configure Interrupt Interface
set irq_intf [ipx::get_bus_interfaces irq -of_objects $core]
if {$irq_intf ne ""} {
    set sens_param [ipx::get_bus_parameters SENSITIVITY -of_objects $irq_intf]
    if {$sens_param eq ""} {
        set sens_param [ipx::add_bus_parameter SENSITIVITY $irq_intf]
    }
    set_property VALUE "LEVEL_HIGH" $sens_param
}

# 10. Configure AXI4-Lite Slave Memory Map
set mem_map [ipx::get_memory_maps s_axi_lite -of_objects $core]
if {$mem_map eq ""} {
    set mem_map [ipx::add_memory_map "s_axi_lite" $core]
    set addr_block [ipx::add_address_block "reg0" $mem_map]
    set_property range "4096" $addr_block
    set_property width "32" $addr_block
    set_property slave_memory_map_ref "s_axi_lite" [ipx::get_bus_interfaces s_axi_lite -of_objects $core]
}

# 11. Configure User Configurable Parameters in Vivado GUI
foreach p {FRAME_WIDTH FRAME_HEIGHT GOP_STRUCTURE BASE_QP RC_ENABLE TARGET_BITRATE_KBPS} {
    set user_param [ipx::get_user_parameters $p -of_objects $core]
    if {$user_param ne ""} {
        set_property value_resolve_type "user" $user_param
    }
}

# Set parameter display names and descriptions
catch {
    set_property display_name "Frame Width" [ipx::get_user_parameters FRAME_WIDTH -of_objects $core]
    set_property description "Luma Frame Width in Pixels (e.g., 64, 128, 256, 1920, 3840)" [ipx::get_user_parameters FRAME_WIDTH -of_objects $core]
    set_property display_name "Frame Height" [ipx::get_user_parameters FRAME_HEIGHT -of_objects $core]
    set_property description "Luma Frame Height in Pixels (e.g., 64, 128, 256, 1080, 2160)" [ipx::get_user_parameters FRAME_HEIGHT -of_objects $core]
    set_property display_name "GOP Structure" [ipx::get_user_parameters GOP_STRUCTURE -of_objects $core]
    set_property description "0: IPP (Low Latency), 1: IPBB (Low-Delay B), 2: Hierarchical B" [ipx::get_user_parameters GOP_STRUCTURE -of_objects $core]
    set_property display_name "Base QP" [ipx::get_user_parameters BASE_QP -of_objects $core]
    set_property description "Default Quantization Parameter [0..51]" [ipx::get_user_parameters BASE_QP -of_objects $core]
    set_property display_name "Rate Control Enable" [ipx::get_user_parameters RC_ENABLE -of_objects $core]
    set_property description "1: Enable Rate Control, 0: Fixed QP" [ipx::get_user_parameters RC_ENABLE -of_objects $core]
    set_property display_name "Target Bitrate (kbps)" [ipx::get_user_parameters TARGET_BITRATE_KBPS -of_objects $core]
    set_property description "Target Bitrate in kbps" [ipx::get_user_parameters TARGET_BITRATE_KBPS -of_objects $core]
}

# A catalog instance must not switch top-level interface variants.
foreach p {EXTENDED_PROFILE_EN C_S_AXIS_VIDEO_DATA_WIDTH} {
    set param [ipx::get_user_parameters -quiet $p -of_objects $core]
    if {$param ne ""} {
        set_property value_resolve_type immediate $param
        set_property enablement_value false $param
    }
}

# 12. Generate XGUI Customization Script
ipx::create_xgui_files $core

# 13. Declare Supported FPGA Architectures
set fam_list [list \
    "zynquplus" "Production" \
    "virtex7"   "Production" \
    "kintex7"   "Production" \
    "zynq"      "Production" \
]
set_property supported_families $fam_list $core

# 14. Run IP Integrity DRC Check
puts "================================================================="
puts " Running IP Integrity Checks..."
puts "================================================================="
set check_status [ipx::check_integrity $core]
puts "ipx::check_integrity status: $check_status"

# 15. Save Core & Update Checksums
ipx::save_core $core
foreach fg_name {xilinx_anylanguagesynthesis xilinx_anylanguagebehavioralsimulation} {
    set fg [ipx::get_file_groups $fg_name -of_objects $core]
    foreach rtl_src [concat $header_files $rtl_files] {
        set rel_name "src/[file tail $rtl_src]"
        if {[llength [ipx::get_files -quiet $rel_name -of_objects $fg]] != 1} {
            error "Missing or duplicate file $rel_name in $fg_name"
        }
    }
}

# Publish only after the full source set is present. Preserve unrelated files.
foreach src [concat $header_files $rtl_files] {
    set packaged [file join $ip_root_dir src [file tail $src]]
    if {![file isfile $packaged]} {error "Missing packaged source $packaged"}
}
foreach subdir {src xgui} {
    file mkdir [file join $ip_destination $subdir]
    foreach src [glob -directory [file join $ip_root_dir $subdir] -types f *] {
        file copy -force $src [file join $ip_destination $subdir [file tail $src]]
    }
}
file copy -force "$ip_root_dir/component.xml" "$ip_destination/component.xml"

puts "================================================================="
puts " HEVC Encoder IP Successfully Packaged!"
puts " Location: [file normalize $ip_destination]"
puts " Manifest: [file normalize $ip_destination/component.xml]"
puts "================================================================="

close_project -delete
if {[file exists $temp_proj_dir]} {
    file delete -force $temp_proj_dir
}
exit 0
