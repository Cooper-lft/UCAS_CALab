`include "mycpu.vh"

module IF_stage (
    input  wire        clk,
    input  wire        reset,
    input  wire        wb_ex,       // WB异常提交，强制重定向并取消旧路径
    input  wire [31:0] ex_entry,    // CSR选出的异常入口
    input  wire        ertn_flush,  // 来自WB：丢弃旧指令并锁存返回目标
    input  wire [31:0] ertn_entry,  // 来自CSR模块：ertn返回地址，由ERA提供
    input  wire        wb_refetch,  // 重取记录到达WB，取消旧路径但不更新异常CSR
    input  wire [31:0] refetch_pc,  // 带重取标记的指令自身PC
    // branch form ID
    input  wire        br_taken,
    input  wire [31:0] br_target,
    input  wire        br_stall,    // ID转移指令的PC尚不能请求时，暂停普通取指（因为简单的阻塞IF不一定保证阻塞pre-IF）
    // IF to ID signal
    input  wire        ID_allowin,
    output wire        IF_to_ID_valid,
    // inst sram
    input  wire [31:0] inst_sram_rdata,
    input  wire        inst_sram_addr_ok,
    input  wire        inst_sram_data_ok,
    output wire [31:0] inst_sram_wdata,
    output wire [31:0] inst_vaddr,  // pre-IF 候选虚拟 PC
    input  wire [`INST_TLB_EXC_WD-1:0] inst_tlb_exception_flags, // core 给出的 {TLBR, PIF, PPI}
    output wire        inst_sram_req, // 取指请求，req与addr_ok同时有效才被接收
    output wire        inst_sram_wr,
    output wire [ 1:0] inst_sram_size,
    output wire [ 3:0] inst_sram_wstrb,
    
    output wire [`IF_TO_ID_BUS_WD-1:0] IF_to_ID_bus,

    // 控制冒险
    input  wire        br_taken_cancel
);

wire        IF_allowin;
wire        IF_readygo;
wire        pipeline_flush;     // 异常、返回与重取均需取消旧指令并强制取新目标
wire        to_IF_valid;        // （可理解成pre-IF_readygo）IF前的预取指令阶段（伪流水级）pre-IF级（发出请求）是否完成了地址请求
reg         IF_valid;

reg  [31:0] pc;
wire [31:0] seq_pc;
wire [31:0] nextpc;
wire [31:0] redirect_target;
wire [31:0] inst;
// 异常相关信息,nextpc_前缀的异常信号说明在pre-IF级的虚址是否存在某些取指阶段的异常
wire        nextpc_adef;        // 候选 PC 未按 4 字节对齐，触发取指地址错
wire        nextpc_tlbr;        // 候选 PC 走 TLB 翻译时未命中，触发重填
wire        nextpc_pif;         // 候选 PC 命中的取指页无效，V=0
wire        nextpc_ppi;         // 候选 PC 命中有效页，但当前特权级不允许取指
wire        nextpc_has_exception;
// 各异常位与虚拟 PC 在同一边沿锁存，送给 ID 时再打包。
reg         IF_adef;            // 随当前虚拟 PC 锁存的取指地址错
reg         IF_tlbr;            // 随当前虚拟 PC 锁存的 TLB 重填异常
reg         IF_pif;             // 随当前虚拟 PC 锁存的取指页无效异常
reg         IF_ppi;             // 随当前虚拟 PC 锁存的取指页特权级异常
wire [`IF_EXCEPTION_BUS_WD-1:0] IF_exception_flags; //IF级的异常向量，包含adef，tlbr，pif，ppi
wire        IF_has_exception;

wire        IF_cancel;          // 本拍异常、返回、重取或分支取消IF中的旧指令
wire        IF_wait_data;       // IF 中有正常取指记录，而且此前尚未缓存返回数据(只有指令码存入buffer中才拉低)
wire        pre_IF_req_allowed; // 允许 pre-IF 发请求或生成取指异常记录
reg         inst_buf_valid;     // 返回已到，但ID还不能接收
reg  [31:0] inst_buf_data;      // 缓存返回的指令码
reg         IF_cancel_pending;  // 已取消的请求尚未返回，收到data_ok后丢弃
reg         redirect_pending;   // 重定向目标的请求尚未完成（之前已经确定了跳转目标，并保存到 redirect_pc，但还没完成目标地址的请求。）
reg  [31:0] redirect_pc;        // 保存重定向信号(产生flush的，包括分支指令，异常取消，ertn和重取)给出的目标地址

assign IF_allowin       = !IF_valid || IF_readygo && ID_allowin;
assign IF_has_exception = IF_adef || IF_tlbr || IF_pif || IF_ppi;   // 包含adef取值地址错和与页相关（tlb相关）的异常
assign IF_readygo       = (IF_has_exception || inst_buf_valid || inst_sram_data_ok) && !IF_cancel_pending;
assign pipeline_flush   = wb_ex || ertn_flush || wb_refetch;
assign IF_cancel        = pipeline_flush || br_taken_cancel;
assign IF_wait_data     = IF_valid && !IF_has_exception && !inst_buf_valid;
// 返回生效当拍不再向ID提交旧路径上的指令。
assign IF_to_ID_valid   = IF_valid && IF_readygo && !IF_cancel && !reset;
// 正常取指等地址握手；异常记录直接进入 IF。
assign to_IF_valid      = (inst_sram_req && inst_sram_addr_ok) ||
                          (pre_IF_req_allowed && nextpc_has_exception);

always @(posedge clk) begin
    if (reset || pipeline_flush || br_taken_cancel) begin
        IF_valid <= 1'b0;
    end
    else if (IF_allowin) begin
        IF_valid <= to_IF_valid;
    end
    // 地址被接收就占据IF，即使指令码还没返回；取消后旧事务由IF_cancel_pending管理。
end

assign inst_sram_wr         = 1'b0;
assign inst_sram_size       = 2'b10;
assign inst_sram_wstrb      = 4'b0;
// pre-IF 检查候选虚拟 PC。本级检测 ADEF（取指地址未按 4 字节对齐）。
// 走 TLB 翻译时（走页表映射且未命中直接映射窗口），core 给出是否有 TLBR（未命中）、PIF（取指页无效）或 PPI（页特权级不合规）。
// ADEF 优先于取指 TLB 异常。IF 将选定的异常标记和虚拟 PC 一起送到 ID。
assign nextpc_adef          = (nextpc[1:0] != 2'b00);
assign {nextpc_tlbr, nextpc_pif, nextpc_ppi} = (nextpc_adef) ? 3'b0 : inst_tlb_exception_flags;
assign nextpc_has_exception = nextpc_adef || nextpc_tlbr || nextpc_pif || nextpc_ppi;
// 采用教材简单方案：IF可接收时才发请求；本实现还限制最多一个未完成取指事务(!IF_cancel_pending && !IF_wait_data)。
// 取消当拍不发新请求，先排空旧响应（如果旧响应的数据到IF级时，如果没有其他限制，则可以发新请求）；已保存的重定向不受普通br_stall阻挡。
// 当前如果有分支指令（导致IF_cancel拉高），当拍也不能发出请求，也得等一拍将分支指令的目标地址送入缓存后才能重新发起请求
assign pre_IF_req_allowed   = !reset && IF_allowin && !IF_cancel && !IF_cancel_pending && (!br_stall || redirect_pending);
assign inst_sram_req        = pre_IF_req_allowed && !nextpc_has_exception;
assign inst_sram_wdata      = 32'b0;
assign inst                 = IF_has_exception ? 32'b0 : inst_buf_valid ? inst_buf_data : inst_sram_rdata;
assign inst_vaddr           = nextpc;

assign seq_pc = pc + 3'h4;
// 取指地址只由顺序 PC 或已锁存的重定向目标给出。
assign nextpc = redirect_pending ? redirect_pc : seq_pc;
// 取消当拍只锁存目标，优先级为异常、返回、重取、分支。
assign redirect_target = wb_ex      ? ex_entry   :
                         ertn_flush ? ertn_entry :
                         wb_refetch ? refetch_pc :
                         br_taken   ? br_target  : nextpc;

assign IF_exception_flags = {IF_adef, IF_tlbr, IF_pif, IF_ppi};
assign IF_to_ID_bus = {pc[31:0], inst[31:0], IF_exception_flags};

always @(posedge clk) begin
    if (reset) begin
        pc <= 32'h1bfffffc; //trick: to make nextpc be 0x1c000000 during reset
        IF_adef <= 1'b0;
        IF_tlbr <= 1'b0;
        IF_pif  <= 1'b0;
        IF_ppi  <= 1'b0;
    end 
    else if(IF_allowin && to_IF_valid) begin // 只有真正进入 IF，才更新对应 PC 和异常标记
        pc <= nextpc;
        IF_adef <= nextpc_adef;
        IF_tlbr <= nextpc_tlbr;
        IF_pif  <= nextpc_pif;
        IF_ppi  <= nextpc_ppi;
    end
end

// data_ok只有一拍；ID阻塞时缓存指令，流出或取消时清除缓存有效位。
always @(posedge clk) begin
    if (reset || IF_cancel || IF_allowin) begin
        inst_buf_valid <= 1'b0;
    end
    else if (IF_wait_data && inst_sram_data_ok && !IF_cancel_pending) begin
        inst_buf_valid <= 1'b1;
    end
end

always @(posedge clk) begin
    if (reset) begin
        inst_buf_data <= 32'b0;
    end
    else if (IF_wait_data && inst_sram_data_ok && !IF_cancel && !IF_cancel_pending) begin
        inst_buf_data <= inst_sram_rdata;
    end
end

// 取消流水有效性不能取消已被外部接收的事务；等待并丢弃其响应。
// 取消与data_ok同拍时，旧响应已经消费，不能留下标记去丢弃下一条。(看IF_cancel优先级低于data_ok)
always @(posedge clk) begin
    if (reset) begin
        IF_cancel_pending <= 1'b0;
    end
    else if (inst_sram_data_ok) begin
        IF_cancel_pending <= 1'b0;
    end
    else if (IF_cancel && IF_wait_data) begin
        IF_cancel_pending <= 1'b1;
    end
end

// 信号可能只持续一拍，目标必须保存到请求握手成功（或取指异常记录进入 IF）。
always @(posedge clk) begin
    if (reset) begin
        redirect_pending <= 1'b0;
        redirect_pc <= 32'b0;
    end
    else if (IF_cancel) begin
        redirect_pending <= 1'b1;
        redirect_pc <= redirect_target;
    end
    else if (IF_allowin && to_IF_valid) begin
        redirect_pending <= 1'b0;
    end
end

endmodule
