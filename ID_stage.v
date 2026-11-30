`include "mycpu.vh"

module ID_stage (
    input  wire        clk,
    input  wire        reset,
    input  wire        wb_ex,       // WB异常提交，优先清空本级年轻指令
    input  wire        ertn_flush,  // 来自WB：ertn本拍生效，取消ID中的年轻指令
    input  wire        wb_refetch,            // WB统一清空带重取标记的旧路径
    input  wire        mmu_state_pending_EX,  // EX中的较老指令将修改TLB或取指相关CSR
    input  wire        mmu_state_pending_MEM, // MEM中的修改尚未完成
    input  wire        mmu_state_pending_WB,  // WB本拍结束后生效，年轻指令仍需重取
    input  wire        has_int,     // 当前有需要响应的中断，从csr.v中接入
    // 以下三个信号表示：前面的CSR写指令或ertn将改变中断使能/状态，但修改尚未生效。 这里涉及RAW数据相关，所以阻塞ID级指令直到写者退出流水线
    // ID必须等它们在WB完成更新后再判断中断；若ertn在WB生效，ID中的旧路径指令会被取消。
    input  wire        int_state_pending_EX,  // 相关指令还在EX，尚未更新CSR (int:interrupt，中断)(EX级存在尚未生效的中断状态修改)
    input  wire        int_state_pending_MEM, // 相关指令已到MEM，仍未更新CSR(EX级存在尚未生效的中断状态修改)
    input  wire        int_state_pending_WB,  // 相关指令已到WB，但要等本周期末的时钟沿才更新CSR

    input  wire        IF_to_ID_valid,
    input  wire [`IF_TO_ID_BUS_WD-1:0] IF_to_ID_bus,

    input  wire        EX_allowin,
    output wire [`ID_TO_EX_BUS_WD-1:0] ID_to_EX_bus,
    output wire        ID_to_EX_valid,

    output wire        ID_allowin,
    // form WB stage
    input  wire        WB_rf_we,
    input  wire [ 4:0] WB_rf_waddr,
    input  wire [31:0] WB_rf_wdata,

    output wire        br_taken,
    output wire [31:0] br_target,
    output wire        br_stall,

    // 判断数据相关的信号，来自EX,MEM,WB级（也被用于前递的判断）
    input  wire        EX_valid,
    input  wire [ 4:0] EX_dest,
    input  wire        EX_rf_we,
    input  wire        load_in_EX,
    input  wire        csr_in_EX,   // EX中有有效CSR指令，其通用寄存器结果尚未就绪
    input  wire [31:0] EX_wdata_forward,

    input  wire        MEM_valid,
    input  wire        load_in_MEM,
    input  wire        ms_forward_ready, // 说明如果ID级要采用MEM级前递的结果，必须等到MEM级准备好才行。如果MEM级有访存，则可能得等拿到rdata后才置起 
    input  wire [ 4:0] MEM_dest,
    input  wire        MEM_rf_we,
    input  wire        csr_in_MEM,  // MEM中有有效CSR指令，仍需等到WB取得返回值
    input  wire [31:0] MEM_wdata_forward,

    input  wire        WB_valid,
    // WB的写使能和目的寄存器号已经在前面声明过了，WB_rf_we, WB_rf_waddr

    // 处理控制冒险
    output wire        br_taken_cancel
);

wire        ID_readygo;
reg [`IF_TO_ID_BUS_WD-1:0] ID_data; // from IF
reg         ID_valid;
wire        pipeline_flush;         // 异常提交、ertn返回和重取共用清空控制。

wire        ID_refetch;       // 当前指令只能作为重取记录向WB传递
reg         refetch_pending;  // 一旦发现MMU修改，持续标记年轻指令直到WB重取清空
wire        mmu_state_pending;
wire [`TLB_OP_WD-1:0] ID_tlb_op;
wire [4:0]  ID_invtlb_op;
wire        data_hazard;
wire        mem_load_hazard;
wire        csr_hazard;   // ID需要EX/MEM中CSR指令将写回的通用寄存器值，必须等待WB
// 前面的指令将改变中断判断所用的CSR状态，而ID现在看到的还是旧状态，所以需要停顿。
// 这与csr_hazard等待CSR指令返回的通用寄存器结果是两种不同的情况。
wire        int_state_hazard;
wire        ID_interrupt;       // 给当前有效指令附加 INT（可响应中断）标记
wire        ID_has_exception;
wire [`EXCEPTION_BUS_WD-1:0] ID_exception_flags;
// 用于解决时序违例，而让涉及前递的跳转指令阻塞在ID级直到EX级指令流入MEM级
// 本次将等待延长到WB，同时阻塞EX、MEM中的相关写寄存器指令。
wire        br_block;
wire        br_need_rj;
wire        br_need_rd;
wire [31:0] rj_value_wb;
wire [31:0] rkd_value_wb;

// WB级前递的数据：
wire [31:0] WB_wdata_forward;
assign WB_wdata_forward = WB_rf_wdata;

assign ID_allowin       = !ID_valid || ID_readygo && EX_allowin;
// 教材7.3.4：前面的指令若要修改中断使能或中断状态，ID需等其在WB更新完成后再判断中断。
// 等待期间ID指令不能进入EX，也不能触发分支跳转或锁存中断标记，避免使用尚未更新的状态。
// 已发现异常的指令不需要正常操作数，可以不等通用寄存器结果；但仍需等待中断状态更新，
// 因为更新后的状态决定它是否应被标记为优先级更高的INT异常。
assign ID_readygo       = !reset && !pipeline_flush && !int_state_hazard &&
                          (ID_refetch || ID_has_exception || (!data_hazard && !mem_load_hazard && !br_block && !csr_hazard));
assign pipeline_flush   = wb_ex || ertn_flush || wb_refetch;
assign ID_to_EX_valid   = ID_valid && ID_readygo;
assign int_state_hazard = ID_valid && (int_state_pending_EX ||
                                      int_state_pending_MEM || int_state_pending_WB);
// 不能只观察当前拍的生产者：IF可能还在等响应，或ID仍在停顿，修改指令已离开WB。
// 用保持位覆盖这段时间；最早的年轻指令到WB后，按它自己的PC重新取指。
assign mmu_state_pending = mmu_state_pending_EX || mmu_state_pending_MEM || mmu_state_pending_WB;
assign ID_refetch = refetch_pending || mmu_state_pending; 
always @(posedge clk) begin
    if (reset || pipeline_flush)
        refetch_pending <= 1'b0; 
    else if (mmu_state_pending) 
        refetch_pending <= 1'b1; 
end
// 每拍根据当前has_int重新判断；只有ID指令被EX接收时，才保存它的INT标记。
// 停顿期间不保存先前的判断结果，以免CSR已经更新，指令却仍带着按旧状态生成的中断标记。
assign ID_interrupt = ID_valid && has_int && !int_state_hazard && !pipeline_flush && !reset;
always @(posedge clk) begin
    if (reset || pipeline_flush) begin
        ID_valid <= 1'b0;
    end
    else if (br_taken_cancel) begin  // 控制冒险
        ID_valid <= 1'b0;
    end
    else if (ID_allowin) begin
        ID_valid <= IF_to_ID_valid;
    end

    if (reset || pipeline_flush) begin // 清除本级流水信息，防止旧控制残留
        ID_data <= {`IF_TO_ID_BUS_WD{1'b0}};
    end
    else if (IF_to_ID_valid && ID_allowin) begin // 未清空且有效传输时锁存
        ID_data <= IF_to_ID_bus;
    end
end

wire [31:0] ID_pc;
wire [31:0] inst;
wire [`IF_EXCEPTION_BUS_WD-1:0] ID_fetch_exception_flags; // 来自 IF 的 {ADEF, TLBR, PIF, PPI}
wire        ID_fetch_exception;
wire [ 2:0] ID_decode_exception_flags; // 本级译码结果 {INE, BRK, SYS}

assign {ID_pc,
        inst,
        ID_fetch_exception_flags} = ID_data;

wire        ID_rf_we;
wire [ 4:0] ID_dest;
wire        ID_sel_rf_res;
wire [31:0] ID_alu_src1;
wire [31:0] ID_alu_src2;
wire [`ALU_OP_WD-1:0] ID_alu_op;
wire [31:0] ID_data_sram_wdata;
wire [ 3:0] ID_data_sram_we;// 仅说明要写数据存储器，但并不是最终的wstrb
wire        ID_data_sram_en;// 表明是合法的load/store指令
wire        ID_is_div;      // 除法或取余指令
wire        ID_div_signed;  // 有符号运算(求商或者取余)
wire        ID_div_is_mod;  // 选择余数，否则选择商
wire [ 1:0] ID_mem_size;    // 00为字节，01为半字，10为字
wire        ID_load_u;      // 进行零扩展
wire        ID_is_rdcntvl;  // EX读取64位计时器的低32位
wire        ID_is_rdcntvh;  // EX读取64位计时器的高32位

// 以下是随指令传递的操作标记/数据，真正的CSR访问使能到WB再用valid限定。
wire        ID_csr_re;       // 三条CSR指令和rdcntid均在WB读取CSR并写回通用寄存器
wire        ID_csr_we;       // csrwr、csrxchg需要更新CSR
wire [`CSR_NUM_WD-1:0] ID_csr_num; // CSR指令取inst[23:10]，rdcntid固定读取TID
wire [31:0] ID_csr_wmask;    // csrwr为全1；csrxchg取经过前递选择的GR[rj]
wire [31:0] ID_csr_wvalue;   // 经过前递选择的GR[rd]，作为CSR写入数据
wire        ID_is_ertn;      // 当前指令为ertn，到WB时据此产生ertn_flush

assign ID_to_EX_bus = {ID_pc,
                       ID_rf_we,
                       ID_dest,
                       ID_sel_rf_res,
                       ID_alu_src1,
                       ID_alu_src2,
                       ID_alu_op,
                       ID_data_sram_wdata,
                       ID_data_sram_we,
                       ID_data_sram_en,
                       ID_is_div,
                       ID_div_signed,
                       ID_div_is_mod,
                       ID_mem_size,
                       ID_load_u,
                       ID_csr_re,
                       ID_csr_we,
                       ID_csr_num,
                       ID_csr_wmask,
                       ID_csr_wvalue,
                       ID_is_ertn,
                       ID_exception_flags,
                       ID_is_rdcntvl,
                       ID_is_rdcntvh,
                       ID_tlb_op,
                       ID_invtlb_op,
                       ID_refetch}; 


// decode
wire        src1_is_pc;
wire        src1_is_0;      // lu12i指令的alu的操作数1应该是0而不是pc或者是寄存器的值，操作数2是立即数
wire        src2_is_imm;
wire        dst_is_r1;
wire        gr_we;          // 寄存器堆写使能
wire        mem_we;
wire        src_reg_is_rd;  // 源目的寄存器是来自rd字段的，即从寄存器堆中读出rd字段的寄存器号的数据(因为可能来自rk字段，当然也可能是立即数)
wire [4: 0] dest;
wire [31:0] rj_value;
wire [31:0] rkd_value;
wire [31:0] imm;
wire [31:0] br_offs;
wire [31:0] jirl_offs;

wire [ 5:0] op_31_26;
wire [ 3:0] op_25_22;
wire [ 1:0] op_21_20;
wire [ 4:0] op_19_15;
wire [ 4:0] rd;
wire [ 4:0] rj;
wire [ 4:0] rk;
wire [11:0] i12;
wire [19:0] i20;
wire [15:0] i16;
wire [25:0] i26;

wire [63:0] op_31_26_d;
wire [15:0] op_25_22_d;
wire [ 3:0] op_21_20_d;
wire [31:0] op_19_15_d;

wire        inst_add_w;
wire        inst_sub_w;
wire        inst_slt;
wire        inst_sltu;
wire        inst_nor;
wire        inst_and;
wire        inst_or;
wire        inst_xor;
wire        inst_slli_w;
wire        inst_srli_w;
wire        inst_srai_w;
wire        inst_addi_w;
wire        inst_ld_w;
wire        inst_st_w;
wire        inst_jirl;
wire        inst_b;
wire        inst_bl;
wire        inst_beq;
wire        inst_bne;
wire        inst_lu12i_w;
wire        inst_slti;
wire        inst_sltui;
wire        inst_andi;
wire        inst_ori;
wire        inst_xori;
wire        inst_sll_w;
wire        inst_srl_w;
wire        inst_sra_w;
wire        inst_pcaddu12i;
wire        inst_div_w;
wire        inst_div_wu;
wire        inst_mod_w;
wire        inst_mod_wu;
wire        inst_mul;
wire        inst_mulh;
wire        inst_mulhu;
wire        inst_blt;
wire        inst_bge;
wire        inst_bltu;
wire        inst_bgeu;
wire        inst_st_b;
wire        inst_st_h;
wire        inst_ld_b;
wire        inst_ld_h;
wire        inst_ld_bu;
wire        inst_ld_hu;
wire        inst_csrrd;
wire        inst_csrwr;
wire        inst_csrxchg;
wire        inst_ertn;
wire        inst_csr;
wire        inst_syscall;       // 译码匹配 syscall，产生 SYS 系统调用异常
wire        inst_break;         // 译码匹配 break，产生 BRK 断点异常
wire        inst_rdcntvl_w;
wire        inst_rdcntvh_w;
wire        inst_rdcntid;
wire        inst_tlbsrch;
wire        inst_tlbrd;
wire        inst_tlbwr;
wire        inst_tlbfill;
wire        inst_invtlb; 
wire        inst_tlb;
wire        inst_known;     // 当前真正实现的指令集合，包含三条rdcnt指令
wire        inst_ine;           // 译码无法识别指令编码，产生 INE 指令不存在异常

wire        inst_cond_branch;
wire        inst_store;
wire        inst_load;

wire        need_ui5;
wire        need_ui12;
wire        need_si12;
wire        need_si16;
wire        need_si20;
wire        need_si26;
wire        src2_is_4;

wire [ 4:0] rf_raddr1;
wire [31:0] rf_rdata1;
wire [ 4:0] rf_raddr2;
wire [31:0] rf_rdata2;

wire        rj_eq_rd;
wire        rj_lt_rd;       // 有符号小于
wire        rj_ltu_rd;      // 无符号小于

// 检查数据冲突
wire [ 4:0] WB_dest;
wire        rj_used;
wire        rk_used;
wire        rd_used;

// 存在前递的表征信号：
wire    EX_forward_valid_prefix;
wire    EX_forward_src1;     // EX级存在前递，说明EX级指令有效, 且EX级有寄存器写使能，且写的目的寄存器号不是0, 然后再比对是rj还是rkd
wire    EX_forward_src2_rk;
wire    EX_forward_src2_rd;
wire    EX_forward_src2;

wire    MEM_forward_valid_prefix;
wire    MEM_forward_src1;
wire    MEM_forward_src2_rk;
wire    MEM_forward_src2_rd;
wire    MEM_forward_src2;

wire    WB_forward_valid_prefix;
wire    WB_forward_src1;
wire    WB_forward_src2_rk;
wire    WB_forward_src2_rd;
wire    WB_forward_src2;

assign op_31_26  = inst[31:26];
assign op_25_22  = inst[25:22];
assign op_21_20  = inst[21:20];
assign op_19_15  = inst[19:15];

assign rd   = inst[ 4: 0];
assign rj   = inst[ 9: 5];
assign rk   = inst[14:10];

assign i12  = inst[21:10];
assign i20  = inst[24: 5];
assign i16  = inst[25:10];
assign i26  = {inst[ 9: 0], inst[25:10]};

decoder_6_64 u_dec0(.in(op_31_26 ), .out(op_31_26_d ));
decoder_4_16 u_dec1(.in(op_25_22 ), .out(op_25_22_d ));
decoder_2_4  u_dec2(.in(op_21_20 ), .out(op_21_20_d ));
decoder_5_32 u_dec3(.in(op_19_15 ), .out(op_19_15_d ));

assign inst_add_w  = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h00];
assign inst_sub_w  = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h02];
assign inst_slt    = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h04];
assign inst_sltu   = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h05];
assign inst_nor    = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h08];
assign inst_and    = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h09];
assign inst_or     = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h0a];
assign inst_xor    = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h0b];
assign inst_slli_w = op_31_26_d[6'h00] & op_25_22_d[4'h1] & op_21_20_d[2'h0] & op_19_15_d[5'h01];
assign inst_srli_w = op_31_26_d[6'h00] & op_25_22_d[4'h1] & op_21_20_d[2'h0] & op_19_15_d[5'h09];
assign inst_srai_w = op_31_26_d[6'h00] & op_25_22_d[4'h1] & op_21_20_d[2'h0] & op_19_15_d[5'h11];
assign inst_addi_w = op_31_26_d[6'h00] & op_25_22_d[4'ha];
assign inst_ld_w   = op_31_26_d[6'h0a] & op_25_22_d[4'h2];
assign inst_st_w   = op_31_26_d[6'h0a] & op_25_22_d[4'h6];
assign inst_jirl   = op_31_26_d[6'h13];
assign inst_b      = op_31_26_d[6'h14];
assign inst_bl     = op_31_26_d[6'h15];
assign inst_beq    = op_31_26_d[6'h16];
assign inst_bne    = op_31_26_d[6'h17];
assign inst_lu12i_w= op_31_26_d[6'h05] & ~inst[25];
// exp10:
assign inst_slti   = op_31_26_d[6'h00] & op_25_22_d[4'h8];
assign inst_sltui  = op_31_26_d[6'h00] & op_25_22_d[4'h9];
assign inst_andi   = op_31_26_d[6'h00] & op_25_22_d[4'hd];
assign inst_ori    = op_31_26_d[6'h00] & op_25_22_d[4'he];
assign inst_xori   = op_31_26_d[6'h00] & op_25_22_d[4'hf];
assign inst_sll_w  = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h0e];
assign inst_srl_w  = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h0f];
assign inst_sra_w  = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h10];
assign inst_pcaddu12i = op_31_26_d[6'h07] & ~inst[25];
assign inst_div_w  = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h2] & op_19_15_d[5'h00];
assign inst_div_wu = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h2] & op_19_15_d[5'h02];
assign inst_mod_w  = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h2] & op_19_15_d[5'h01];
assign inst_mod_wu = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h2] & op_19_15_d[5'h03];
assign inst_mul    = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h18];
assign inst_mulh   = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h19];
assign inst_mulhu  = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h1] & op_19_15_d[5'h1a];
// exp11:
assign inst_blt    = op_31_26_d[6'h18];
assign inst_bge    = op_31_26_d[6'h19];
assign inst_bltu   = op_31_26_d[6'h1a];
assign inst_bgeu   = op_31_26_d[6'h1b];
assign inst_st_b   = op_31_26_d[6'h0a] & op_25_22_d[4'h4];
assign inst_st_h   = op_31_26_d[6'h0a] & op_25_22_d[4'h5];
assign inst_ld_b   = op_31_26_d[6'h0a] & op_25_22_d[4'h0];
assign inst_ld_h   = op_31_26_d[6'h0a] & op_25_22_d[4'h1];
assign inst_ld_bu  = op_31_26_d[6'h0a] & op_25_22_d[4'h8];
assign inst_ld_hu  = op_31_26_d[6'h0a] & op_25_22_d[4'h9];

// exp12：rj字段为0/1时用于区分csrrd/csrwr，不表示需要读GR[0]/GR[1]；
// 其余编号表示csrxchg，此时GR[rj]才是写掩码。ertn直接匹配完整指令码。
assign inst_csrrd   = (inst[31:24] == `CSR_OPCODE) && (rj == 5'd0);
assign inst_csrwr   = (inst[31:24] == `CSR_OPCODE) && (rj == 5'd1);
assign inst_csrxchg = (inst[31:24] == `CSR_OPCODE) && (rj != 5'd0) && (rj != 5'd1);
assign inst_ertn    = (inst == `INST_ERTN);
assign inst_csr     = inst_csrrd | inst_csrwr | inst_csrxchg;
assign inst_syscall = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h2] & op_19_15_d[5'h16];
// break与syscall只用高17位识别，低15位code不参与指令类型判断或异常子码生成。
assign inst_break   = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h2] & op_19_15_d[5'h14];

// rj和rd同时为0的重叠编码按rdcntvl处理，结果写r0被丢弃，不产生软件可见差异。
assign inst_rdcntvl_w = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h0] & op_19_15_d[5'h00] & (rk == 5'h18) & (rj == 5'b0);
assign inst_rdcntvh_w = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h0] & op_19_15_d[5'h00] & (rk == 5'h19) & (rj == 5'b0);
assign inst_rdcntid   = op_31_26_d[6'h00] & op_25_22_d[4'h0] & op_21_20_d[2'h0] & op_19_15_d[5'h00] & (rk == 5'h18) & (rd == 5'b0) & (rj != 5'b0);

// INVTLB低5位是op，7~31属于保留编码，按原有INE异常路径处理。
assign inst_tlbsrch = (inst == `INST_TLBSRCH);
assign inst_tlbrd   = (inst == `INST_TLBRD);
assign inst_tlbwr   = (inst == `INST_TLBWR);
assign inst_tlbfill = (inst == `INST_TLBFILL);
assign inst_invtlb = (inst[31:15] == `INVTLB_OPCODE) && (rd <= 5'd6);
assign inst_tlb    = inst_tlbsrch | inst_tlbrd | inst_tlbwr | inst_tlbfill | inst_invtlb;
assign ID_tlb_op   = {`TLB_OP_WD{!ID_has_exception && !ID_refetch}} &
                     {inst_tlbsrch, inst_tlbrd, inst_tlbwr, inst_tlbfill, inst_invtlb};
assign ID_invtlb_op = rd;

assign inst_known   = inst_add_w     | inst_sub_w     | inst_slt         | inst_sltu     |
                      inst_nor       | inst_and       | inst_or          | inst_xor      |
                      inst_slli_w    | inst_srli_w    | inst_srai_w      | inst_addi_w   |
                      inst_lu12i_w   | inst_pcaddu12i | inst_slti        | inst_sltui    |
                      inst_andi      | inst_ori       | inst_xori        | inst_sll_w    | inst_srl_w | inst_sra_w   |
                      inst_mul       | inst_mulh      | inst_mulhu       |
                      inst_div_w     | inst_div_wu    | inst_mod_w       | inst_mod_wu   |
                      inst_load      | inst_store     | inst_cond_branch | inst_jirl     | inst_b     | inst_bl      |
                      inst_csr       | inst_ertn      | inst_syscall     | inst_break    |
                      inst_rdcntvl_w | inst_rdcntvh_w | inst_rdcntid     | inst_tlb;

// ID 检测 INE（无法识别的指令编码）、BRK（break）和 SYS（syscall）。
// CSR 有可响应的中断时，ID 为当前指令附加 INT 标记，提交时优先报告 INT。
// IF 已标记异常时，跳过占位指令的译码异常判断，并将取指异常继续传给 EX。
assign inst_ine     = !inst_known;
assign ID_fetch_exception        = (ID_fetch_exception_flags != 0);
assign ID_decode_exception_flags = (ID_fetch_exception) ? 3'b0 : {inst_ine, inst_break, inst_syscall};
assign ID_exception_flags   = (ID_refetch) ? {`EXCEPTION_BUS_WD{1'b0}} :
                              {ID_interrupt, ID_fetch_exception_flags, ID_decode_exception_flags,
                              {(1 + `DATA_TLB_EXC_WD){1'b0}}};   // 低位填充0，1位ALE和5位TLB相关异常(EX级)
assign ID_has_exception     = (ID_exception_flags != 0);

assign ID_csr_re     = (inst_csr | inst_rdcntid) && !ID_has_exception && !ID_refetch;  // rdcntid复用WB读CSR的通路
assign ID_csr_we     = (inst_csrwr | inst_csrxchg) && !ID_has_exception && !ID_refetch;
assign ID_csr_num    = inst_rdcntid ? `CSR_TID : inst[23:10];           // 计时器编号来自TID
// 仅CSR写指令使用掩码/写入值；其余指令无需将这些字段置零，由WB的csr_we屏蔽。
assign ID_csr_wmask  = inst_csrxchg ? rj_value : 32'hffffffff;
assign ID_csr_wvalue = rkd_value;
assign ID_is_ertn    = inst_ertn && !ID_has_exception && !ID_refetch;
assign ID_is_rdcntvl = inst_rdcntvl_w && !ID_has_exception && !ID_refetch;
assign ID_is_rdcntvh = inst_rdcntvh_w && !ID_has_exception && !ID_refetch;

assign inst_cond_branch = inst_beq  | inst_bne  | inst_blt  | inst_bge   | inst_bltu  | inst_bgeu;
assign inst_store       = inst_st_w | inst_st_b | inst_st_h;
assign inst_load        = inst_ld_w | inst_ld_b | inst_ld_h | inst_ld_bu | inst_ld_hu;

//---------------------------------------
assign ID_alu_op[ 0] = inst_add_w | inst_addi_w | inst_load | inst_store
                    | inst_jirl | inst_bl | inst_pcaddu12i;
assign ID_alu_op[ 1] = inst_sub_w;
assign ID_alu_op[ 2] = inst_slt | inst_slti;
assign ID_alu_op[ 3] = inst_sltu | inst_sltui;
assign ID_alu_op[ 4] = inst_and | inst_andi;
assign ID_alu_op[ 5] = inst_nor;
assign ID_alu_op[ 6] = inst_or | inst_ori;
assign ID_alu_op[ 7] = inst_xor | inst_xori;
assign ID_alu_op[ 8] = inst_slli_w | inst_sll_w;
assign ID_alu_op[ 9] = inst_srli_w | inst_srl_w;
assign ID_alu_op[10] = inst_srai_w | inst_sra_w;
assign ID_alu_op[11] = inst_lu12i_w;
assign ID_alu_op[12] = inst_mul;
assign ID_alu_op[13] = inst_mulh;
assign ID_alu_op[14] = inst_mulhu;
// 立即数
assign need_ui5   =  inst_slli_w | inst_srli_w | inst_srai_w;
assign need_ui12  =  inst_andi | inst_ori | inst_xori;
assign need_si12  =  inst_addi_w | inst_load | inst_store | inst_slti | inst_sltui;
assign need_si16  =  inst_jirl | inst_cond_branch;
assign need_si20  =  inst_lu12i_w | inst_pcaddu12i;
assign need_si26  =  inst_b | inst_bl;
assign src2_is_4  =  inst_jirl | inst_bl;

assign imm = src2_is_4 ? 32'h4                      :
             need_si20 ? {i20[19:0], 12'b0}         :
             need_ui5  ? {27'b0, inst[14:10]}       :
             need_ui12 ? {20'b0, i12[11:0]}         :
                         {{20{i12[11]}}, i12[11:0]} ;

assign br_offs = need_si26 ? {{ 4{i26[25]}}, i26[25:0], 2'b0} :
                             {{14{i16[15]}}, i16[15:0], 2'b0} ;

assign jirl_offs = {{14{i16[15]}}, i16[15:0], 2'b0};

assign src_reg_is_rd = inst_cond_branch | inst_store | inst_csrwr | inst_csrxchg;

assign src1_is_pc    = inst_jirl | inst_bl | inst_pcaddu12i;
assign src1_is_0     = inst_lu12i_w;    // lu12i指令的alu的操作数1应该是0而不是pc或者是寄存器的值，操作数2是立即数

assign src2_is_imm   = inst_slli_w |
                       inst_srli_w |
                       inst_srai_w |
                       inst_addi_w |
                       inst_slti   |
                       inst_sltui  |
                       inst_andi   |
                       inst_ori    |
                       inst_xori   |
                       inst_load   |
                       inst_store  |
                       inst_lu12i_w|
                       inst_pcaddu12i |
                       inst_jirl   |
                       inst_bl     ;

assign ID_sel_rf_res    = inst_load;
assign dst_is_r1        = inst_bl;

// 涉及寄存器堆写操作
assign gr_we            = ~inst_store & ~inst_cond_branch & ~inst_b & ~inst_ertn & ~inst_syscall & ~inst_break & ~inst_ine & ~inst_tlb;
assign mem_we           = inst_store;
assign ID_dest          = dst_is_r1    ? 5'd1 :
                          inst_rdcntid ? rj   :
                                         rd   ;    // rdcntid写rj，其余rdcnt指令写rd
assign ID_rf_we         = gr_we && ID_valid && !ID_has_exception && !ID_refetch;

assign rf_raddr1 = rj;
assign rf_raddr2 = src_reg_is_rd ? rd :rk;
regfile u_regfile(
    .clk   (clk        ),
    .raddr1(rf_raddr1  ),
    .rdata1(rf_rdata1  ),
    .raddr2(rf_raddr2  ),
    .rdata2(rf_rdata2  ),
    .we    (WB_rf_we   ),
    .waddr (WB_rf_waddr),
    .wdata (WB_rf_wdata)
    );


assign rj_eq_rd  = (rj_value_wb == rkd_value_wb);
assign rj_lt_rd  = ($signed(rj_value_wb) < $signed(rkd_value_wb));
assign rj_ltu_rd = (rj_value_wb < rkd_value_wb);
assign br_taken  = (   inst_beq  &&  rj_eq_rd
                    || inst_bne  &&  !rj_eq_rd
                    || inst_blt  &&  rj_lt_rd
                    || inst_bge  &&  !rj_lt_rd
                    || inst_bltu &&  rj_ltu_rd
                    || inst_bgeu &&  !rj_ltu_rd
                    || inst_jirl
                    || inst_bl
                    || inst_b
                   ) && ID_valid && ID_readygo && EX_allowin && !ID_has_exception && !ID_refetch; // 只有正常指令有效发射时才能改变取指PC；中断标记同样禁止跳转
// 如果ID级目标地址还没有计算完（因为需要load指令在MEM级的前递，但数据还没到CPU时），需要告诉pre-IF级，让其暂停发请求）
assign br_stall = ID_valid && !ID_has_exception && !ID_refetch &&
                  (inst_cond_branch || inst_jirl || inst_b || inst_bl) &&
                  !(ID_readygo && EX_allowin);
// ID级如果需要MEM级的load指令前递的结果，就必须阻塞直到MEM级的data RAM将数据传到MEM级(..._data_ok)
assign mem_load_hazard = ID_valid && load_in_MEM && !ms_forward_ready && (MEM_dest != 5'b0) &&
                       ((rj_used && MEM_dest == rj) || (rk_used && MEM_dest == rk) || (rd_used && MEM_dest == rd));
// ID级计算的分支指令目标地址
assign br_target = (inst_cond_branch || inst_bl || inst_b) ? (ID_pc + br_offs) :
                                                   /*inst_jirl*/ (rj_value_wb + jirl_offs);
// 复用原有WB前递通路，涉及前递的跳转指令的寄存器值只用WB级前递结果和寄存器堆的结果，不用EX级、MEM级结果，避免时序违例
// 在上述方案上进一步去掉MEM前递，分支比较和jirl目标只选择WB结果或寄存器堆。
assign rj_value_wb  = WB_forward_src1 ? WB_wdata_forward : rf_rdata1;
assign rkd_value_wb = WB_forward_src2 ? WB_wdata_forward : rf_rdata2;

assign ID_alu_src1 = (src1_is_pc) ? ID_pc[31:0] :
                     (src1_is_0 ) ? 32'b0 : rj_value;
assign ID_alu_src2 = (src2_is_imm)? imm   : rkd_value;

assign ID_data_sram_we      = {4{mem_we && ID_valid && !ID_has_exception && !ID_refetch}};
assign ID_data_sram_en      = ID_valid && (inst_store || inst_load) && !ID_has_exception && !ID_refetch;
assign ID_data_sram_wdata   = rkd_value;

assign ID_mem_size          = (inst_ld_b | inst_ld_bu | inst_st_b) ? 2'b00 :
                              (inst_ld_h | inst_ld_hu | inst_st_h) ? 2'b01 :
                               2'b10;
assign ID_load_u            = inst_ld_bu | inst_ld_hu;

// 除法相关的信号：
assign ID_is_div     = inst_div_w | inst_div_wu | inst_mod_w | inst_mod_wu;
assign ID_div_signed = inst_div_w | inst_mod_w;
assign ID_div_is_mod = inst_mod_w | inst_mod_wu;

assign  WB_dest    = WB_rf_waddr;

// load在EX时尚无结果；CSR指令的结果则要等到WB，下面分别判断这两类相关。
assign data_hazard = ID_valid && load_in_EX && (EX_dest != 5'b0) && (
                     rk_used && (EX_dest == rk) ||
                     rd_used && (EX_dest == rd) ||
                     rj_used && (EX_dest == rj)
                     );

// 检查的是CSR指令返回值引起的通用寄存器RAW，而不是两条指令访问同一CSR。
// 只有ID实际使用的源寄存器与目的寄存器匹配才停顿；目的寄存器为r0时无需等待。
assign csr_hazard = ID_valid && (
                    (EX_valid && EX_rf_we && csr_in_EX && (EX_dest != 5'b0) &&
                     ((rj_used && EX_dest == rj) ||
                      (rk_used && EX_dest == rk) ||
                      (rd_used && EX_dest == rd))) ||
                    (MEM_valid && MEM_rf_we && csr_in_MEM && (MEM_dest != 5'b0) &&
                     ((rj_used && MEM_dest == rj) ||
                      (rk_used && MEM_dest == rk) ||
                      (rd_used && MEM_dest == rd)))
                    );

// 跳转指令中需要rj前递结果的（注意包含jirl）
assign  br_need_rj = inst_cond_branch || inst_jirl;
// 跳转指令中需要rd前递结果的
assign  br_need_rd = inst_cond_branch;
// 如果涉及前递的跳转指令需要当前EX级的前递结果，则让ID级跳转指令阻塞
// MEM中的相关指令也必须等待，防止读到寄存器堆或WB中更旧的值。
assign  br_block   = ID_valid && (
                     (EX_valid && EX_rf_we && (EX_dest != 5'b0) &&
                      ((br_need_rj && (EX_dest == rj)) ||
                       (br_need_rd && (EX_dest == rd)))) ||
                     (MEM_valid && MEM_rf_we && (MEM_dest != 5'b0) &&
                      ((br_need_rj && (MEM_dest == rj)) ||
                       (br_need_rd && (MEM_dest == rd))))
                     );

assign rj_used = inst_add_w         |
                 inst_sub_w         |
                 inst_slt           |
                 inst_sltu          |
                 inst_nor           |
                 inst_and           |
                 inst_or            |
                 inst_xor           |
                 inst_slli_w        |
                 inst_srli_w        |
                 inst_srai_w        |
                 inst_addi_w        |
                 inst_slti          |
                 inst_sltui         |
                 inst_andi          |
                 inst_ori           |
                 inst_xori          |
                 inst_sll_w         |
                 inst_srl_w         |
                 inst_sra_w         |
                 inst_load          |
                 inst_store         |
                 inst_jirl          |
                 inst_cond_branch   |
                 inst_div_w         |
                 inst_div_wu        |
                 inst_mod_w         |
                 inst_mod_wu        |
                 inst_mul           |
                 inst_mulh          |
                 inst_mulhu         |
                 inst_csrxchg       |
                 inst_invtlb;

assign rk_used = inst_add_w  |
                 inst_sub_w  |
                 inst_slt    |
                 inst_sltu   |
                 inst_nor    |
                 inst_and    |
                 inst_or     |
                 inst_xor    |
                 inst_sll_w  |
                 inst_srl_w  |
                 inst_sra_w  |
                 inst_div_w  |
                 inst_div_wu |
                 inst_mod_w  |
                 inst_mod_wu |
                 inst_mul    |
                 inst_mulh   |
                 inst_mulhu  |
                 inst_invtlb;
                 
assign rd_used = inst_store | inst_cond_branch | inst_csrwr | inst_csrxchg;

// CSR的真实返回值到WB才可用，禁止将其EX/MEM阶段的ALU输出当作有效前递值。
assign  EX_forward_valid_prefix     = EX_valid && EX_rf_we && !csr_in_EX && EX_dest != 5'b0;
assign  EX_forward_src1             = EX_forward_valid_prefix && rj_used && EX_dest == rj;
assign  EX_forward_src2_rk          = EX_forward_valid_prefix  &&  EX_dest  == rk;
assign  EX_forward_src2_rd          = EX_forward_valid_prefix  &&  EX_dest  == rd;
assign  EX_forward_src2             = (rk_used && EX_forward_src2_rk) || (rd_used && EX_forward_src2_rd);

assign  MEM_forward_valid_prefix    = ms_forward_ready && MEM_rf_we && !csr_in_MEM && MEM_dest != 5'b0;
assign  MEM_forward_src1            = MEM_forward_valid_prefix && rj_used && MEM_dest == rj;
assign  MEM_forward_src2_rk         = MEM_forward_valid_prefix  &&  MEM_dest == rk;
assign  MEM_forward_src2_rd         = MEM_forward_valid_prefix  &&  MEM_dest == rd;
assign  MEM_forward_src2            = (rk_used && MEM_forward_src2_rk) || (rd_used && MEM_forward_src2_rd);

assign  WB_forward_valid_prefix     = WB_valid  &&  WB_rf_we   &&  WB_dest  != 5'b0;
assign  WB_forward_src1             = WB_forward_valid_prefix && rj_used && WB_dest == rj;
assign  WB_forward_src2_rk          = WB_forward_valid_prefix  &&  WB_dest  == rk;
assign  WB_forward_src2_rd          = WB_forward_valid_prefix  &&  WB_dest  == rd;
assign  WB_forward_src2             = (rk_used && WB_forward_src2_rk) || (rd_used && WB_forward_src2_rd);

// 前递的数据选择,四选一优先级多路选择器
assign rj_value  = (EX_forward_src1 )? EX_wdata_forward  :
                   (MEM_forward_src1)? MEM_wdata_forward :
                   (WB_forward_src1 )? WB_wdata_forward  :
                    rf_rdata1;
assign rkd_value = (EX_forward_src2 )? EX_wdata_forward  :
                   (MEM_forward_src2)? MEM_wdata_forward :
                   (WB_forward_src2 )? WB_wdata_forward  :
                    rf_rdata2;

// 控制冒险
assign br_taken_cancel = br_taken;  // 表明IF级已经取到的指令（或者还在取回来路上的）需要被取消

endmodule
