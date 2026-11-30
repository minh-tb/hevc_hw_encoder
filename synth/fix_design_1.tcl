#=============================================================================
# fix_design_1.tcl
# Fixes and validates the design_1 Block Design in hevc_ip:
#   1. Sets clk_wiz output frequency to 50 MHz (matching hevc_encoder_0/clk)
#      and active-low resetn so it shares external reset_n with rst_clk_wiz_100M.
#   2. Configures v_proc_ss_0 to 1 Sample Per Clock (32-bit TDATA matching
#      hevc_encoder_0/s_axis_video) and connects v_proc_ss_0/m_axis -> s_axis_video.
#   3. Disconnects the erroneous hevc_encoder_0/m_axi_mem -> v_proc_ss_0/s_axi_ctrl
#      path, configures axi_smc (1 Slave -> 2 Masters) to route an external
#      S_AXI_CTRL master port to both hevc_encoder_0/s_axi_lite and v_proc_ss_0/s_axi_ctrl,
#      and exposes m_axi_mem, s_axis_video_in, m_axis_bitstream, irq, clk_in1, and reset_n.
#   4. Assigns all BD addresses, validates design_1 with 0 errors, saves design_1,
#      and generates the top-level HDL wrapper.
#=============================================================================

puts "================================================================="
puts " Fixing Block Design: design_1"
puts "================================================================="

catch {set_param general.maxThreads 2}

if {[llength [get_projects -quiet]] == 0} {
    if {[info exists ::env(TEST_XPR)]} {
        open_project $::env(TEST_XPR)
    } else {
        open_project hevc_ip/hevc_ip.xpr
    }
}

# Ensure design_1 is open
set cur_bd [current_bd_design -quiet]
if {$cur_bd eq ""} {
    set bd_files [get_files -quiet *design_1.bd]
    if {[llength $bd_files] > 0} {
        open_bd_design [lindex $bd_files 0]
    } else {
        error "Could not find design_1.bd in the current project."
    }
}

# 1. Remove any existing broken interface nets and scalar nets we are reconfiguring
foreach intf_net_name {axi_smc_M00_AXI axi_smc_M01_AXI hevc_encoder_0_m_axi_mem v_proc_ss_0_m_axis S_AXI_CTRL_1} {
    set n [get_bd_intf_nets -quiet $intf_net_name]
    if {$n ne ""} {
        delete_bd_objs $n
    }
}

# Remove any previously created external ports/intf_ports so script is idempotent
foreach p_name {clk_in1 clk_out_50m reset_n irq} {
    set p [get_bd_ports -quiet $p_name]
    if {$p ne ""} {
        delete_bd_objs $p
    }
}
foreach ip_name {S_AXI_CTRL M_AXI_MEM S_AXIS_VIDEO_IN M_AXIS_BITSTREAM} {
    set ip [get_bd_intf_ports -quiet $ip_name]
    if {$ip ne ""} {
        delete_bd_objs $ip
    }
}

# 2. Configure Clocking Wizard (clk_wiz) -> 50 MHz output, Active-Low resetn, Single-ended clock
set clk_wiz_cell [get_bd_cells -quiet clk_wiz]
if {$clk_wiz_cell ne ""} {
    set_property -dict [list \
        CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {50.000} \
        CONFIG.RESET_TYPE {ACTIVE_LOW} \
        CONFIG.RESET_PORT {resetn} \
        CONFIG.PRIM_SOURCE {Single_ended_clock_capable_pin} \
    ] $clk_wiz_cell
}

# 3. Configure Video Processing Subsystem (v_proc_ss_0) -> 1 Sample/Clk, 10-bit (32-bit TDATA)
set vpss_cell [get_bd_cells -quiet v_proc_ss_0]
if {$vpss_cell ne ""} {
    set_property -dict [list \
        CONFIG.C_TOPOLOGY {3} \
        CONFIG.C_SAMPLES_PER_CLK {1} \
        CONFIG.C_MAX_DATA_WIDTH {10} \
        CONFIG.C_MAX_COLS {128} \
        CONFIG.C_MAX_ROWS {128} \
    ] $vpss_cell
}

# 4. Configure AXI SmartConnect (axi_smc) -> 1 Slave (S00_AXI), 2 Masters (M00_AXI, M01_AXI)
#    to route host AXI4-Lite control to both hevc_encoder_0/s_axi_lite and v_proc_ss_0/s_axi_ctrl
set smc_cell [get_bd_cells -quiet axi_smc]
if {$smc_cell ne ""} {
    set_property -dict [list \
        CONFIG.NUM_SI {1} \
        CONFIG.NUM_MI {2} \
        CONFIG.NUM_CLKS {1} \
    ] $smc_cell
}

# 5. Reconnect Clocks and Resets cleanly at 50 MHz
set clk_port [create_bd_port -dir I -type clk -freq_hz 50000000 clk_in1]
connect_bd_net $clk_port [get_bd_pins clk_wiz/clk_in1]

set rst_port [create_bd_port -dir I -type rst reset_n]
set_property CONFIG.POLARITY {ACTIVE_LOW} $rst_port
connect_bd_net $rst_port [get_bd_pins clk_wiz/resetn]
connect_bd_net $rst_port [get_bd_pins rst_clk_wiz_100M/ext_reset_in]

# Ensure clk_out1 and peripheral_aresetn are connected to all blocks
foreach pin_path {hevc_encoder_0/clk axi_smc/aclk rst_clk_wiz_100M/slowest_sync_clk v_proc_ss_0/aclk} {
    set pin [get_bd_pins -quiet $pin_path]
    if {$pin ne "" && [get_bd_nets -quiet -of_objects $pin] eq ""} {
        connect_bd_net [get_bd_pins clk_wiz/clk_out1] $pin
    }
}
if {[get_bd_nets -quiet -of_objects [get_bd_pins rst_clk_wiz_100M/dcm_locked]] eq ""} {
    connect_bd_net [get_bd_pins clk_wiz/locked] [get_bd_pins rst_clk_wiz_100M/dcm_locked]
}

foreach rst_pin_path {hevc_encoder_0/rst_n v_proc_ss_0/aresetn axi_smc/aresetn} {
    set rpin [get_bd_pins -quiet $rst_pin_path]
    if {$rpin ne "" && [get_bd_nets -quiet -of_objects $rpin] eq ""} {
        connect_bd_net [get_bd_pins rst_clk_wiz_100M/peripheral_aresetn] $rpin
    }
}

# 6. Connect Video Processing Subsystem output stream -> HEVC Encoder input stream
connect_bd_intf_net [get_bd_intf_pins v_proc_ss_0/m_axis] [get_bd_intf_pins hevc_encoder_0/s_axis_video]

# 7. Connect AXI SmartConnect Masters -> v_proc_ss_0/s_axi_ctrl & hevc_encoder_0/s_axi_lite
connect_bd_intf_net [get_bd_intf_pins axi_smc/M00_AXI] [get_bd_intf_pins v_proc_ss_0/s_axi_ctrl]
connect_bd_intf_net [get_bd_intf_pins axi_smc/M01_AXI] [get_bd_intf_pins hevc_encoder_0/s_axi_lite]

# 8. Expose External Interfaces via make_bd_intf_pins_external (inherits exact DATA_WIDTH, ADDR_WIDTH, FREQ_HZ, and CLK_DOMAIN)
make_bd_intf_pins_external [get_bd_intf_pins axi_smc/S00_AXI]
set s_axi_ctrl_ext [get_bd_intf_ports S00_AXI_0]
set_property name S_AXI_CTRL $s_axi_ctrl_ext
set_property -dict [list \
    CONFIG.PROTOCOL {AXI4LITE} \
    CONFIG.ADDR_WIDTH {32} \
    CONFIG.DATA_WIDTH {32} \
] $s_axi_ctrl_ext

make_bd_intf_pins_external [get_bd_intf_pins hevc_encoder_0/m_axi_mem]
set m_axi_mem_ext [get_bd_intf_ports m_axi_mem_0]
set_property name M_AXI_MEM $m_axi_mem_ext

make_bd_intf_pins_external [get_bd_intf_pins v_proc_ss_0/s_axis]
set s_axis_in_ext [get_bd_intf_ports s_axis_0]
set_property name S_AXIS_VIDEO_IN $s_axis_in_ext

make_bd_intf_pins_external [get_bd_intf_pins hevc_encoder_0/m_axis_bitstream]
set m_axis_bs_ext [get_bd_intf_ports m_axis_bitstream_0]
set_property name M_AXIS_BITSTREAM $m_axis_bs_ext

set irq_ext [create_bd_port -dir O -type intr irq]
connect_bd_net [get_bd_pins hevc_encoder_0/irq] $irq_ext

# Associate all external AXI/AXIS bus interfaces with the 50 MHz clk_wiz/clk_out1 domain
set clk_out_port [create_bd_port -dir O -type clk clk_out_50m]
connect_bd_net [get_bd_pins clk_wiz/clk_out1] $clk_out_port
set_property CONFIG.ASSOCIATED_BUSIF {S_AXI_CTRL:M_AXI_MEM:S_AXIS_VIDEO_IN:M_AXIS_BITSTREAM} $clk_out_port

# 9. Clear Stale Address Segments and Re-Assign Cleanly
set old_segs [get_bd_addr_segs -quiet -of_objects [get_bd_addr_spaces -quiet]]
if {[llength $old_segs] > 0} {
    catch {delete_bd_objs $old_segs}
}
assign_bd_address
catch {
    set_property offset 0x00000000 [get_bd_addr_segs {S_AXI_CTRL/SEG_hevc_encoder_0_reg0}]
    set_property range  4K         [get_bd_addr_segs {S_AXI_CTRL/SEG_hevc_encoder_0_reg0}]
    set_property offset 0x00010000 [get_bd_addr_segs {S_AXI_CTRL/SEG_v_proc_ss_0_Reg}]
    set_property range  64K        [get_bd_addr_segs {S_AXI_CTRL/SEG_v_proc_ss_0_Reg}]
}
catch {
    set_property offset 0x00000000 [get_bd_addr_segs {hevc_encoder_0/m_axi_mem/SEG_M_AXI_MEM_Reg}]
    set_property range  2G         [get_bd_addr_segs {hevc_encoder_0/m_axi_mem/SEG_M_AXI_MEM_Reg}]
}

# 10. Regenerate Layout, Validate, and Save
regenerate_bd_layout
validate_bd_design
save_bd_design

# 11. Create / Update Top-Level HDL Wrapper
set bd_file [get_files design_1.bd]
set wrapper_path [make_wrapper -files $bd_file -top]
add_files -norecurse $wrapper_path
set_property top design_1_wrapper [current_fileset]
set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} -value {-mode out_of_context} -objects [get_runs synth_1]

puts "================================================================="
puts " \[SUCCESS\] design_1 Fixed, Validated, Saved, and Wrapped!"
puts "================================================================="
