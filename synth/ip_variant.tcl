# Select one of the two hardware interfaces built from the same RTL.
set ip_major 1
if {[info exists env(HEVC_IP_VERSION)]} {
    set ip_major $env(HEVC_IP_VERSION)
}
if {$ip_major ni {1 2}} {error "HEVC_IP_VERSION must be 1 or 2"}
set ip_version "${ip_major}.0"
set ip_repo_path "ip_repo/hevc_encoder_v${ip_major}_0"
set top_module [expr {$ip_major == 2 ? "hevc_encoder_v2_axi_top" : "hevc_encoder_axi_top"}]
set video_width [expr {$ip_major == 2 ? 64 : 32}]
