// Liveness harness for the static firewall. The firewall RTL is read without
// FORMAL, so only the obligations below are checked. Everything is observed
// through ports: a request is outstanding from its accepted handshake until
// its response handshake (or a reset).
module firewall_live (
  input wire clk, rst_n,
  input wire req_valid, input wire [31:0] req_addr, input wire req_write, input wire [31:0] req_wdata,
  input wire rsp_ready,
  input wire mem_req_ready,
  input wire mem_rsp_valid, input wire mem_rsp_error, input wire [31:0] mem_rsp_rdata,
  input wire cfg_valid, input wire [1:0] cfg_index,
  input wire cfg_enable, input wire [31:0] cfg_base, cfg_limit, input wire cfg_read, cfg_write
);
  wire req_ready, rsp_valid, rsp_error, mem_req_valid, mem_req_write, mem_rsp_ready, cfg_ready;
  wire [31:0] rsp_rdata, mem_req_addr, mem_req_wdata;
  firewall dut (.*);

  reg first = 1'b1;
  reg outstanding = 1'b0;
  always @(posedge clk) begin
    first <= 1'b0;
    if (!rst_n) outstanding <= 1'b0;
    else if (req_valid && req_ready) outstanding <= 1'b1;
    else if (rsp_valid && rsp_ready) outstanding <= 1'b0;
  end

  always @* begin
    // Same start as the safety proofs: reset in the first modelled cycle.
    if (first) assume (!rst_n);
    // Fairness: memory and the requester do not stall forever. Requests,
    // addresses, policy writes and later resets stay unconstrained.
    assume property (s_eventually (!mem_req_valid || mem_req_ready));
    assume property (s_eventually (!mem_rsp_ready || mem_rsp_valid));
    assume property (s_eventually (!rsp_valid || rsp_ready));
    // Liveness: no accepted request stays outstanding forever.
    assert property (s_eventually !outstanding);
  end
endmodule
