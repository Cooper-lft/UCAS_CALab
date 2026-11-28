`include "mycpu.vh"

module MEM_stage (
    input  wire        clk,
    input  wire        reset,
    input  wire        wb_ex,       // 异常提交时清空MEM中的年轻指令
    input  wire        ertn_flush,  // 来自WB：清除本级valid，禁止将年轻指令送入WB

    input  wire        wb_refetch,
    output wire        refetch_in_MEM,      // 有效重取记录阻止年轻EX访存、除法及INVTLB
    output wire        mmu_state_pending_MEM,
    output wire        tlbsrch_pending_MEM,

    input  wire        EX_to_MEM_valid,
    input  wire        WB_allowin,
    input  wire [`EX_TO_MEM_BUS_WD-1:0] EX_to_MEM_bus,
    input  wire [31:0] MEM_data_sram_rdata,
    input  wire        MEM_data_sram_data_ok,
    output wire        load_in_MEM,         // load指令在MEM级
    output wire        ms_forward_ready,    // 说明如果ID级要采用MEM级前递的结果，必须等到MEM级准备好才行。如果MEM级有访存，则可能得等拿到rdata后才置起

    output wire        MEM_allowin,
    output wire        MEM_to_WB_valid,
    output wire [`MEM_TO_WB_BUS_WD-1:0] MEM_to_WB_bus,

    // data_harzard detect & forward path
    output wire        ms_valid,
    output wire [ 4:0] ms_dest,
    output wire        ms_rf_we,
    output wire [31:0] MEM_wdata_forward,
    output wire        csr_in_MEM,  // 已结合MEM_valid的CSR标记，通知ID继续等待WB返回值
    output wire        ertn_in_MEM, // 已结合MEM_valid的ertn标记，通知EX禁止年轻访存和除法请求
    output wire        mem_ex,      // 任意有效异常位于MEM时，通知EX提前屏蔽请求
    // MEM中有一条会影响中断判断的CSR写指令或ertn，但这些修改要到WB才生效。
    // ID此时判断是否响应中断，可能使用修改前的旧状态，因此需要暂停发射，等待较老指令完成状态更新
    // 若是ertn，则由它在WB产生的冲刷取消ID中的年轻指令。
    output wire        int_state_pending_MEM
);

wire       MEM_readygo;
reg        MEM_valid;
reg [`EX_TO_MEM_BUS_WD-1:0] MEM_data;
wire        pipeline_flush;

// 
wire        MEM_mem_wait;   // 表明是load/store指令，MEM级需要多周期，因为要访存
reg         mem_done;       // 访存结果拿到了（写操作数据已写入/读操作已拿到rdata），即接收到data_ok信号的下一拍为1
reg  [31:0] mem_rdata_buf;
wire [31:0] MEM_read_data;
assign MEM_read_data = (mem_done) ? mem_rdata_buf : MEM_data_sram_rdata;
assign MEM_readygo = !MEM_mem_wait || mem_done || MEM_data_sram_data_ok;
always @(posedge clk) begin
    if (reset || pipeline_flush || MEM_allowin) begin
        mem_done <= 1'b0;
        mem_rdata_buf <= 32'b0;
    end else if (MEM_valid && MEM_mem_wait && MEM_data_sram_data_ok && !mem_done) begin
        mem_done <= 1'b1;
        mem_rdata_buf <= MEM_data_sram_rdata;
    end
end

assign MEM_to_WB_valid  = MEM_valid && MEM_readygo && !pipeline_flush;
assign MEM_allowin      = !MEM_valid || MEM_to_WB_valid && WB_allowin; 
assign pipeline_flush = wb_ex || ertn_flush || wb_refetch;
always @(posedge clk) begin
    if (reset || pipeline_flush) begin
        MEM_valid <= 1'b0;
    end
    else if (MEM_allowin) begin
        MEM_valid <= EX_to_MEM_valid;
    end

    if (reset || pipeline_flush) begin
        MEM_data <= {`EX_TO_MEM_BUS_WD{1'b0}};
    end
    else if (MEM_allowin && EX_to_MEM_valid) begin
        MEM_data <= EX_to_MEM_bus;
    end
end

wire [31:0] MEM_pc;
wire        MEM_rf_we;
wire [ 4:0] MEM_dest;
wire        MEM_sel_rf_res; // when MEM_sel_rf_res == 1, final result is from data_sram(load inst); else from EX state
wire [31:0] MEM_alu_res;
wire [31:0] MEM_res;
wire [ 1:0] MEM_mem_size;
wire        MEM_load_unsigned;
wire [ 1:0] MEM_addr_low;   // load 锁存的有效地址低两位
wire [ 7:0] MEM_load_byte;  // load 选择所需字节
wire [15:0] MEM_load_half;  // load 选择所需半字
wire [31:0] MEM_load_res;   // load 最终加载值
// 从EX锁存并传至WB的CSR信息；MEM本级只传递，不执行CSR访问。
wire        MEM_csr_re;       // WB需读取CSR旧值
wire        MEM_csr_we;       // WB需更新CSR
wire [`CSR_NUM_WD-1:0] MEM_csr_num; // CSR编号
wire [31:0] MEM_csr_wmask;    // 随指令传递的写掩码
wire [31:0] MEM_csr_wvalue;   // 随指令传递的写入值
wire        MEM_is_ertn;      // 到WB后产生返回生效信号
wire [`EXCEPTION_BUS_WD-1:0] MEM_exception_flags; // 锁存并向WB传递的全部异常标记
wire        MEM_has_exception;
wire [31:0] MEM_vaddr;        // EX计算的完整访存地址，与MEM选择出的load结果分开保存

wire [`TLB_OP_WD-1:0] MEM_tlb_op;
wire       MEM_tlbsrch_found;
wire [`TLB_IDX_WD-1:0] MEM_tlbsrch_index;
wire       MEM_refetch;

assign {MEM_pc,
        MEM_rf_we,
        MEM_dest,
        MEM_sel_rf_res,
        MEM_alu_res,
        MEM_mem_size,
        MEM_load_unsigned,
        MEM_addr_low,
        MEM_csr_re,
        MEM_csr_we,
        MEM_csr_num,
        MEM_csr_wmask,
        MEM_csr_wvalue,
        MEM_is_ertn,
        MEM_exception_flags,
        MEM_vaddr,
        MEM_mem_wait,
        MEM_tlb_op,
        MEM_tlbsrch_found,
        MEM_tlbsrch_index,
        MEM_refetch}           = MEM_data;

assign MEM_to_WB_bus        = {MEM_pc,
                              MEM_rf_we,
                              MEM_dest,
                              MEM_res,
                              MEM_csr_re,
                              MEM_csr_we,
                              MEM_csr_num,
                              MEM_csr_wmask,
                              MEM_csr_wvalue,
                              MEM_is_ertn,
                              MEM_exception_flags,
                              MEM_vaddr,
                              MEM_tlb_op,
                              MEM_tlbsrch_found,
                              MEM_tlbsrch_index,
                              MEM_refetch};
                            
// 从返回的32位数据中选出本次load要读取的字节或半字，再扩展成32位结果
// 选取需要的字节数据
assign MEM_load_byte        = (MEM_addr_low == 2'b00) ? MEM_read_data[ 7:0]  :
                              (MEM_addr_low == 2'b01) ? MEM_read_data[15:8]  :
                              (MEM_addr_low == 2'b10) ? MEM_read_data[23:16] :
                                                        MEM_read_data[31:24];
// 选取需要的半字数据
assign MEM_load_half        = MEM_addr_low[1] ? MEM_read_data[31:16] : MEM_read_data[15:0];
// 拼接得到最终符号或者零扩展后的32位数据
assign MEM_load_res         = (MEM_mem_size == 2'b00) ? {{24{!MEM_load_unsigned && MEM_load_byte[7]}}, MEM_load_byte} :  // 字节符号或零扩展。
                              (MEM_mem_size == 2'b01) ? {{16{!MEM_load_unsigned && MEM_load_half[15]}}, MEM_load_half} : // 半字符号或零扩展。
                                                        MEM_read_data;

assign MEM_res              = (MEM_sel_rf_res) ? MEM_load_res : MEM_alu_res;

// forward
assign ms_valid              = MEM_valid;
assign ms_dest               = MEM_dest;
assign ms_rf_we              = MEM_rf_we && !MEM_has_exception && !MEM_refetch;
assign MEM_wdata_forward     = MEM_res;
assign MEM_has_exception     = MEM_exception_flags[`EXC_INT]  |
                               MEM_exception_flags[`EXC_ADEF] |
                               MEM_exception_flags[`EXC_INE]  |
                               MEM_exception_flags[`EXC_BRK]  |
                               MEM_exception_flags[`EXC_SYS]  |
                               MEM_exception_flags[`EXC_ALE];
assign csr_in_MEM            = MEM_valid  && MEM_csr_re  && !MEM_has_exception && !MEM_refetch;
assign ertn_in_MEM           = MEM_valid  && MEM_is_ertn && !MEM_has_exception && !MEM_refetch;
assign mem_ex                = MEM_valid  && MEM_has_exception;
assign int_state_pending_MEM = MEM_valid  && !reset      && !MEM_has_exception && !MEM_refetch &&
                              (MEM_is_ertn || (MEM_csr_we  && `CSR_INT_RELATED(MEM_csr_num)));


assign load_in_MEM           = MEM_valid && MEM_sel_rf_res && MEM_mem_wait && !MEM_has_exception && !MEM_refetch;
assign ms_forward_ready      = MEM_to_WB_valid && !MEM_has_exception && !MEM_refetch;
assign refetch_in_MEM        = MEM_valid && MEM_refetch;
assign mmu_state_pending_MEM = MEM_valid && !reset && !pipeline_flush && !MEM_has_exception && !MEM_refetch &&
                               (MEM_tlb_op[`TLB_RD] || MEM_tlb_op[`TLB_WR] || MEM_tlb_op[`TLB_FILL] ||
                                MEM_tlb_op[`TLB_INV] || (MEM_csr_we && `CSR_MMU_RELATED(MEM_csr_num)));
assign tlbsrch_pending_MEM = MEM_valid && !reset && !MEM_has_exception && !MEM_refetch &&
                             (MEM_tlb_op[`TLB_RD] || (MEM_csr_we && `CSR_TLBSRCH_RELATED(MEM_csr_num)));
endmodule
