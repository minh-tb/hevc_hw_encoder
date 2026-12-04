# For 150 MHz (use 6.250 and 1.250 instead for 160 MHz)
create_clock -period 6.667 -name clk [get_ports clk]
set_clock_uncertainty -setup 0.200 [get_clocks clk]
set_clock_uncertainty -hold  0.000 [get_clocks clk]
set _xlnx_shared_i0 [get_ports -filter {DIRECTION == IN && NAME !~ "*clk*"}]
set_input_delay  -clock clk -max 1.333 $_xlnx_shared_i0
set_input_delay  -clock clk -min 0.250 $_xlnx_shared_i0
set _xlnx_shared_i1 [all_outputs]
set_output_delay -clock clk -max 1.333 $_xlnx_shared_i1
set_output_delay -clock clk -min 0.250 $_xlnx_shared_i1