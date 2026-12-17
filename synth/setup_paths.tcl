# Run on a saved synthesis checkpoint, without updating the design or its constraints.
# vivado -mode batch -source synth/setup_paths.tcl -tclargs <dcp> <output-dir>
if {$argc != 2} { error "Expected checkpoint and output directory" }
lassign $argv dcp out
file mkdir $out
open_checkpoint $dcp

# A single path per violating endpoint matches Vivado's TNS accounting.
# Validate the count against the new timing summary in the Python gate.
report_timing_summary -delay_type max -max_paths 1 -file [file join $out setup_summary.rpt]
set paths [get_timing_paths -delay_type max -slack_lesser_than 0 -nworst 1 -max_paths 1000000]
set fp [open [file join $out setup_endpoints.tsv] w]
puts $fp "slack_ns\tsource\tdestination"
foreach p $paths {
    puts $fp [join [list [get_property SLACK $p] [get_property STARTPOINT_PIN $p] [get_property ENDPOINT_PIN $p]] "\t"]
}
close $fp
puts "Negative setup paths: [llength $paths]"
# Use one clock object rather than expanding the entire register collection.
# The gate checks that both endpoints resolve to clocked cells.
set domain [get_clocks clk]
if {[llength $domain] != 1} { error "Expected one clock named clk" }
report_timing -from $domain -to $domain -delay_type max -max_paths 1 -file [file join $out register_path.rpt]
close_design
exit 0
