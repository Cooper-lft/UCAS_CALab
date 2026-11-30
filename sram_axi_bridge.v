module sram_axi_bridge(
    input  wire          aclk,
    input  wire          aresetn,
    input  wire          inst_sram_req,
    input  wire          inst_sram_wr,
    input  wire [ 1:0]   inst_sram_size,
    output wire          inst_sram_addr_ok,
    output wire          inst_sram_data_ok,
    input  wire [ 3:0]   inst_sram_wstrb,
    input  wire [31:0]   inst_sram_addr,
    input  wire [31:0]   inst_sram_wdata,
    output wire [31:0]   inst_sram_rdata,
    input  wire          data_sram_req,
    input  wire          data_sram_wr,
    input  wire [ 1:0]   data_sram_size,
    output wire          data_sram_addr_ok,
    output wire          data_sram_data_ok,
    input  wire [ 3:0]   data_sram_wstrb,
    input  wire [31:0]   data_sram_addr,
    input  wire [31:0]   data_sram_wdata,
    output wire [31:0]   data_sram_rdata,
    output wire [ 3:0]   arid,
    output wire [31:0]   araddr,
    output wire [ 7:0]   arlen,
    output wire [ 2:0]   arsize,
    output wire [ 1:0]   arburst,
    output wire [ 1:0]   arlock,
    output wire [ 3:0]   arcache,
    output wire [ 2:0]   arprot,
    output wire          arvalid,
    input  wire          arready,
    input  wire [ 3:0]   rid,
    input  wire [31:0]   rdata,
    input  wire [ 1:0]   rresp,
    input  wire          rlast,
    input  wire          rvalid,
    output wire          rready,
    output wire [ 3:0]   awid,
    output wire [31:0]   awaddr,
    output wire [ 7:0]   awlen,
    output wire [ 2:0]   awsize,
    output wire [ 1:0]   awburst,
    output wire [ 1:0]   awlock,
    output wire [ 3:0]   awcache,
    output wire [ 2:0]   awprot,
    output wire          awvalid,
    input  wire          awready,
    output wire [ 3:0]   wid,
    output wire [31:0]   wdata,
    output wire [ 3:0]   wstrb,
    output wire          wlast,
    output wire          wvalid,
    input  wire          wready,
    input  wire [ 3:0]   bid,
    input  wire [ 1:0]   bresp,
    input  wire          bvalid,
    output wire          bready
);


reg         ar_pending, ar_is_data;// 缓存读地址 来源
reg         inst_busy, data_busy, inst_issued, data_issued;// 取值/读请求，AR握手
reg [31:0]  rd_addr, wr_addr, wr_data;
reg [ 1:0]  rd_size, wr_size;
reg [ 3:0]  wr_strb;
reg         wr_busy, aw_sent, w_sent; //是否成功
wire        data_write_ready    = aresetn && !data_busy;
// 写事务在收到 B 响应前始终占用 data_busy，期间数据读请求不能进入。
wire        data_read_ready     = aresetn && !ar_pending && !data_busy;
assign  data_sram_addr_ok       = data_sram_wr ? data_write_ready : data_read_ready;
wire        take_write          = data_sram_req && data_sram_wr && data_sram_addr_ok;  // 有req 并且有能力接受，有些请求
wire        take_read_data      = data_sram_req && !data_sram_wr && data_sram_addr_ok;
wire        inst_conflict       = (wr_busy && inst_sram_addr[31:2] == wr_addr[31:2]) // 缓存写请求冲突
                                || (take_write && inst_sram_addr[31:2] == data_sram_addr[31:2]); //当前数据请求是写
assign inst_sram_addr_ok        = aresetn && !ar_pending && !inst_busy
                                && !inst_sram_wr && !inst_conflict && !take_read_data;//没有接收别的读请求
wire        take_read_inst      = inst_sram_req && inst_sram_addr_ok;
// addr_ok 表示可以接收；req && addr_ok 才表示桥接收并缓存请求。
assign  arvalid     = aresetn && ar_pending;
assign  arid        = ar_is_data ? 4'd1 : 4'd0;
assign  araddr      = rd_addr;
assign  arsize      = {1'b0,rd_size};
assign  arlen       = 8'd0;
assign  arburst     = 2'b01;
assign  arlock      = 2'b0;
assign  arcache     = 4'b0;
assign  arprot      = 3'b0;
wire    ar_fire     = arvalid && arready;
assign  rready      = aresetn && ((rid == 0 && inst_issued) || (rid == 1 && data_issued)); // 请求和结果对应起来。
wire    read_done           = rvalid && rready && rlast; //rlast 表示是否最后一拍
wire    inst_done           = read_done && rid == 0;
wire    data_done           = read_done && rid == 1;
assign  inst_sram_data_ok   = inst_done;
assign  inst_sram_rdata     = rdata;
assign  data_sram_rdata     = rdata;
// AW 与 W 独立握手；成功后撤销各自 valid，避免重复发送。
assign awvalid      = aresetn && wr_busy && !aw_sent;
assign wvalid       = aresetn && wr_busy && !w_sent;
assign awid         = 4'd1;
assign wid          = 4'd1;
assign awaddr       = wr_addr;
assign awsize       = {1'b0,wr_size};
assign awlen        = 8'd0;
assign awburst      = 2'b01;
assign awlock       = 2'b0;
assign awcache      = 4'b0;
assign awprot       = 3'b0;
assign wdata        = wr_data;
assign wstrb        = wr_strb;
assign wlast        = 1'b1;
assign bready       = aresetn && wr_busy && aw_sent && w_sent;
wire   write_done           = bvalid && bready; // 不需记忆，立即完成
assign data_sram_data_ok    = data_done || write_done; // 数据读或者写完成了
always @(posedge aclk) begin
    if (!aresetn) begin
        ar_pending  <= 0; ar_is_data    <= 0;
        inst_busy   <= 0; data_busy     <= 0;
        inst_issued <= 0; data_issued   <= 0;
        rd_addr <= 0; rd_size <= 0;
        wr_addr <= 0; wr_data <= 0; wr_size <= 0; wr_strb <= 0;
        wr_busy <= 0; aw_sent <= 0; w_sent  <= 0;
    end else begin
        if (take_read_inst || take_read_data) begin
            ar_pending <= 1;
            ar_is_data <= take_read_data;
            rd_addr <= take_read_data ? data_sram_addr : inst_sram_addr;
            rd_size <= take_read_data ? data_sram_size : inst_sram_size;
        end
        if (ar_fire) begin
            ar_pending       <= 0;
            if (ar_is_data) data_issued <= 1;
            else inst_issued <= 1;
        end
        if (take_read_inst) inst_busy <= 1;
        if (take_read_data || take_write) data_busy <= 1;
        if (inst_done) begin 
            inst_busy   <= 0;
            inst_issued <= 0;
        end
        if (data_done) begin 
            data_busy   <= 0;
            data_issued <= 0;
        end
        if (take_write) begin
            wr_busy <= 1; aw_sent <= 0; w_sent <= 0;
            wr_addr <= data_sram_addr; wr_data <= data_sram_wdata;
            wr_size <= data_sram_size; wr_strb <= data_sram_wstrb;
        end
        if (awvalid && awready) aw_sent <= 1;
        if (wvalid  && wready ) w_sent  <= 1; //需记忆，两个必须都到达
        if (write_done) begin
            wr_busy   <= 0;
            data_busy <= 0; 
        end
    end
end
// 当前实验没有总线错误异常接口；仿真中显式检查响应及事务 ID。
// synthesis translate_off
always @(posedge aclk) if (aresetn) begin
    if (rvalid && (rresp != 0 || !rlast ||
        !((rid == 0 && inst_issued) || (rid == 1 && data_issued))))
        $fatal(1, "Unexpected AXI read response");
    if (write_done && (bresp != 0 || bid != 1))
        $fatal(1, "Unexpected AXI write response");
end
// synthesis translate_on
endmodule
