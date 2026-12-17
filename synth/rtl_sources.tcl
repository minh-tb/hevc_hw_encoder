# Shared by Vivado and ModelSim. Resolve paths from the checkout, including OOC snapshots.
set hevc_root [file dirname [file dirname [file normalize [info script]]]]
set hevc_manifest [file join $hevc_root rtl rtl_filelist.f]
set fh [open $hevc_manifest r]
set entries [split [read $fh] "\n"]
close $fh
set rtl_files {}
set header_files {}
set rtl_include_dirs {}
set hevc_basenames {}
foreach entry $entries {
    regsub {//.*$} $entry {} entry
    set entry [string trim $entry]
    if {$entry eq ""} {continue}
    if {[regexp {^\+incdir\+(.+)$} $entry -> dir]} {
        if {![file isdirectory [file join $hevc_root $dir]]} {error "Missing include directory $dir"}
        lappend rtl_include_dirs [file join $hevc_root $dir]
        continue
    }
    set path [file join $hevc_root $entry]
    if {![regexp {^rtl/[\w/.-]+\.vh?$} $entry] || [lsearch -exact [file split $entry] ..] >= 0 || ![file isfile $path]} {
        error "Invalid or missing file in $hevc_manifest: $entry"
    }
    set basename [string tolower [file tail $path]]
    if {[lsearch -exact $hevc_basenames $basename] >= 0} {error "Duplicate IP filename $basename"}
    lappend hevc_basenames $basename
    if {[file extension $path] eq ".vh"} {
        lappend header_files $path
    } else {
        lappend rtl_files $path
    }
}
if {[llength $rtl_files] != 75 || [llength $header_files] != 3} {
    error "Expected 75 Verilog design units and 3 headers in $hevc_manifest"
}
# init_tables.vh contains case items included directly inside ctx_model_store.
set global_headers [lsearch -all -inline -not -glob $header_files */init_tables.vh]
