// 单笔未完成事务；数据访问优先。已接收请求必须完成，不随流水线 flush 撤销。
module sram_axi_bridge(
    input wire          aclk,
    input wire          aresetn,
    input wire          inst_sram_req,
    input wire          inst_sram_wr,
    input wire [ 1:0]   inst_sram_size,
    output wire          inst_sram_addr_ok,
    output wire          inst_sram_data_ok,
    input wire [ 3:0]   inst_sram_wstrb,
    input wire [31:0]   inst_sram_addr,
    input wire [31:0]   inst_sram_wdata,
    output wire [31:0]   inst_sram_rdata,
    input wire          data_sram_req,
    input wire          data_sram_wr,
    input wire [ 1:0]   data_sram_size,
    output wire          data_sram_addr_ok,
    output wire          data_sram_data_ok,
    input wire [ 3:0]   data_sram_wstrb,
    input wire [31:0]   data_sram_addr,
    input wire [31:0]   data_sram_wdata,
    output wire [31:0]   data_sram_rdata,
    output wire [3:0]    arid,
    output wire [31:0]   araddr,
    output wire [7:0]    arlen,
    output wire [2:0]    arsize,
    output wire [1:0]    arburst,
    output wire [1:0]    arlock,
    output wire [3:0]    arcache,
    output wire [2:0]    arprot,
    output wire          arvalid,
    input wire          arready,
    input wire [3:0]    rid,
    input wire [31:0]   rdata,
    input wire [1:0]    rresp,
    input wire          rlast,
    input wire          rvalid,
    output wire          rready,
    output wire [3:0]    awid,
    output wire [31:0]   awaddr,
    output wire [7:0]    awlen,
    output wire [2:0]    awsize,
    output wire [1:0]    awburst,
    output wire [1:0]    awlock,
    output wire [3:0]    awcache,
    output wire [2:0]    awprot,
    output wire          awvalid,
    input wire          awready,
    output wire [3:0]    wid,
    output wire [31:0]   wdata,
    output wire [3:0]    wstrb,
    output wire          wlast,
    output wire          wvalid,
    input wire          wready,
    input wire [3:0]    bid,
    input wire [1:0]    bresp,
    input wire          bvalid,
    output wire          bready
);

localparam IDLE=3'd0, READ_ADDR=3'd1, READ_DATA=3'd2,
           WRITE_SEND=3'd3, WRITE_RESP=3'd4;
reg [2:0] state;
reg [31:0] req_addr_r, req_wdata_r;
reg [1:0] req_size_r;
reg [3:0] req_wstrb_r;
reg req_is_data, aw_sent, w_sent;
wire take_data = aresetn && state == IDLE && data_sram_req;
wire take_inst = aresetn && state == IDLE && !data_sram_req && inst_sram_req;
// addr_ok 表示桥已缓存请求，不要求此时 AXI 已经接收地址。
assign data_sram_addr_ok = take_data;
assign inst_sram_addr_ok = take_inst;
assign arvalid = aresetn && state == READ_ADDR;
assign arid = req_is_data ? 4'd1 : 4'd0;
assign araddr = req_addr_r;
assign arlen = 8'd0;
assign arsize = {1'b0,req_size_r};
assign arburst = 2'b01;
assign arlock = 2'b0;
assign arcache = 4'b0;
assign arprot = 3'b0;
assign rready = aresetn && state == READ_DATA;
wire read_done = rvalid && rready && rlast;
assign inst_sram_data_ok = read_done && !req_is_data;
assign inst_sram_rdata = rdata;
assign data_sram_rdata = rdata;
// AW 与 W 独立握手；成功后撤销各自 valid，避免重复发送。
assign awvalid = aresetn && state == WRITE_SEND && !aw_sent;
assign wvalid = aresetn && state == WRITE_SEND && !w_sent;
assign awid = 4'd1;
assign awaddr = req_addr_r;
assign awlen = 8'd0;
assign awsize = {1'b0,req_size_r};
assign awburst = 2'b01;
assign awlock = 2'b0;
assign awcache = 4'b0;
assign awprot = 3'b0;
assign wid = 4'd1;
assign wdata = req_wdata_r;
assign wstrb = req_wstrb_r;
assign wlast = 1'b1;
wire aw_complete = aw_sent || (awvalid && awready);
wire w_complete = w_sent || (wvalid && wready);
assign bready = aresetn && state == WRITE_RESP;
wire write_done = bvalid && bready;
assign data_sram_data_ok = (read_done && req_is_data) || write_done;

always @(posedge aclk) begin
    if (!aresetn) begin
        state <= IDLE;
        req_addr_r <= 32'b0;
        req_wdata_r <= 32'b0;
        req_size_r <= 2'b0;
        req_wstrb_r <= 4'b0;
        req_is_data <= 1'b0;
        aw_sent <= 1'b0;
        w_sent <= 1'b0;
    end else begin
        case (state)
            IDLE: begin
                if (take_data || take_inst) begin
                    req_is_data <= take_data;
                    req_addr_r <= take_data ? data_sram_addr : inst_sram_addr;
                    req_size_r <= take_data ? data_sram_size : inst_sram_size;
                    req_wdata_r <= data_sram_wdata;
                    req_wstrb_r <= data_sram_wstrb;
                    aw_sent <= 1'b0;
                    w_sent <= 1'b0;
                    state <= (take_data && data_sram_wr) ? WRITE_SEND : READ_ADDR;
                end
            end
            READ_ADDR: if (arvalid && arready) state <= READ_DATA;
            READ_DATA: if (read_done) state <= IDLE;
            WRITE_SEND: begin
                if (awvalid && awready) aw_sent <= 1'b1;
                if (wvalid && wready) w_sent <= 1'b1;
                if (aw_complete && w_complete) state <= WRITE_RESP;
            end
            WRITE_RESP: if (write_done) state <= IDLE;
            default: state <= IDLE;
        endcase
    end
end
// 当前实验没有总线错误异常接口；仿真中显式检查响应及事务 ID。
// synthesis translate_off
always @(posedge aclk) if (aresetn) begin
    if (rvalid && rready && (rresp != 2'b00 || rid != arid || !rlast))
        $fatal(1, "Unexpected AXI read response");
    if (write_done && (bresp != 2'b00 || bid != awid))
        $fatal(1, "Unexpected AXI write response");
end
// synthesis translate_on
endmodule
