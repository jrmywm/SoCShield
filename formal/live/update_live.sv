// Liveness harness for both update schemes (SHADOW=0 stop-and-program,
// SHADOW=1 inactive-bank programming). The RTL is read without FORMAL, so
// only these obligations are checked, all observed through ports.
//  - Every accepted request eventually receives its response.
//  - Every drain finishes: in stop mode the drain starts when an update
//    begins and ends when the policy becomes programmable (cfg_ready); in
//    shadow mode it starts when a commit is accepted and ends with
//    commit_ack.
module update_live #(parameter SHADOW=0, parameter CHECK=0) (
  input wire clk, rst_n,
  input wire req_valid, input wire [31:0] req_addr, input wire req_write, input wire [31:0] req_wdata,
  input wire rsp_ready,
  input wire mem_req_ready,
  input wire mem_rsp_valid, input wire mem_rsp_error, input wire [31:0] mem_rsp_rdata,
  input wire update_begin_valid, input wire commit_valid,
  input wire cfg_valid, input wire [1:0] cfg_index,
  input wire cfg_enable, input wire [31:0] cfg_base, cfg_limit, input wire cfg_read, cfg_write
);
  wire req_ready, rsp_valid, rsp_error, mem_req_valid, mem_req_write, mem_rsp_ready;
  wire update_begin_ready, commit_ready, commit_ack, update_busy, cfg_ready;
  wire [31:0] rsp_rdata, mem_req_addr, mem_req_wdata;
  firewall_update #(.SHADOW(SHADOW)) dut (.*);

  wire begin_fire = update_begin_valid && update_begin_ready;
  wire commit_fire = commit_valid && commit_ready;
  wire drain_start = SHADOW ? commit_fire : begin_fire;
  wire drain_done = SHADOW ? commit_ack : cfg_ready;

  reg first = 1'b1;
  reg outstanding = 1'b0;
  reg draining = 1'b0;
  always @(posedge clk) begin
    first <= 1'b0;
    if (!rst_n) begin
      outstanding <= 1'b0;
      draining <= 1'b0;
    end else begin
      if (req_valid && req_ready) outstanding <= 1'b1;
      else if (rsp_valid && rsp_ready) outstanding <= 1'b0;
      if (drain_start) draining <= 1'b1;
      else if (drain_done) draining <= 1'b0;
    end
  end

  always @* begin
    if (first) assume (!rst_n);
    // Fairness on the memory side and the upstream response consumer only.
    // The trusted controller is not required to finish programming or to
    // commit, so these properties do not claim that an update completes.
    assume property (s_eventually (!mem_req_valid || mem_req_ready));
    assume property (s_eventually (!mem_rsp_ready || mem_rsp_valid));
    assume property (s_eventually (!rsp_valid || rsp_ready));
    // One liveness obligation per run (CHECK=0 requests, CHECK=1 drain).
    if (CHECK == 0) assert property (s_eventually !outstanding);
    else assert property (s_eventually !draining);
  end
endmodule
