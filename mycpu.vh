`ifndef MYCPU_H
`define MYCPU_H

`define ALU_OP_WD           15  // ALU操作控制向量的位数
`define CSR_NUM_WD          14  // CSR编号位数，对应CSR指令的inst[23:10]

// TLB有16项，Index为4位；TLB操作标记不使用指令编码作为内部控制值
`define TLBNUM             16
`define TLB_IDX_WD         $clog2(`TLBNUM)
`define TLB_OP_WD          5
`define TLB_SRCH           4
`define TLB_RD             3
`define TLB_WR             2
`define TLB_FILL           1
`define TLB_INV            0
// EX之后携带操作标记、查找是否命中和命中索引；各级另外携带一位重取标记。
`define TLB_BUS_WD         (`TLB_OP_WD + 1 + `TLB_IDX_WD)

// 随指令从ID传至WB的附加信息，共81位；
// {读CSR标记, 写CSR标记, CSR编号, 写掩码, 写入值, ertn标记}
`define CSR_BUS_WD          (1 + 1 + `CSR_NUM_WD + 32 + 32 + 1)

// 取指 TLB 标记：{TLBR, PIF, PPI}；数据 TLB 标记：{TLBR, PIL, PIS, PPI, PME}。
`define INST_TLB_EXC_WD     3
`define DATA_TLB_EXC_WD     5
`define IF_EXCEPTION_BUS_WD (1 + `INST_TLB_EXC_WD)
// 异常向量现按中断、取指、译码、执行的顺序从高位到低位排列。
`define EXCEPTION_BUS_WD    14  // 整个异常向量的长度
`define EXC_INT             13  // 中断（在ID级采样）
// IF
`define EXC_ADEF            12  // 取指地址错，本实现为虚拟 PC 未按 4 字节对齐
`define EXC_IF_TLBR         11  // 取指 TLB 未命中，触发 TLB 重填异常
`define EXC_PIF             10  // 取指页无效：TLB 命中且页的 V=0
`define EXC_IF_PPI           9  // 取指页特权级不合规
// ID
`define EXC_INE              8  // 指令不存在异常：译码无法识别指令编码
`define EXC_BRK              7  // break 指令触发的断点异常
`define EXC_SYS              6  // syscall 指令触发的系统调用异常
`define EXC_ALE              5  // load/store 地址未按访问宽度对齐
// EX
`define EXC_EX_TLBR          4  // load/store 的 TLB 未命中，触发 TLB 重填异常
`define EXC_PIL              3  // load 页无效：TLB 命中且页的 V=0
`define EXC_PIS              2  // store 页无效：TLB 命中且页的 V=0
`define EXC_EX_PPI           1  // load/store 页特权级不合规
`define EXC_PME              0  // 页修改异常：store 命中有效且特权级合规的页，但 D=0
// 原总线字段宽度 + CSR附加信息；146表示ID总线中除ALU控制向量外的原字段总宽度。
// IF->ID 携带 PC、指令及取指异常；其余级使用完整异常向量。
// EX 之后携带出错虚地址，取指异常使用虚拟 PC，访存异常使用访存虚地址。
`define IF_TO_ID_BUS_WD     (64 + `IF_EXCEPTION_BUS_WD)
`define ID_TO_EX_BUS_WD     (146 + `ALU_OP_WD + `CSR_BUS_WD + `EXCEPTION_BUS_WD + 2 + `TLB_OP_WD + 5 + 1)
`define EX_TO_MEM_BUS_WD    (76 + `CSR_BUS_WD + `EXCEPTION_BUS_WD + 32 + 1 + `TLB_BUS_WD + 1)
`define MEM_TO_WB_BUS_WD    (70 + `CSR_BUS_WD + `EXCEPTION_BUS_WD + 32 + `TLB_BUS_WD + 1)

`define CSR_OPCODE          8'h04           // 三条CSR指令共有的inst[31:24]编码
`define INST_ERTN           32'h06483800    // ertn无操作数，直接匹配完整指令码
`define INST_TLBSRCH        32'h06482800
`define INST_TLBRD          32'h06482c00
`define INST_TLBWR          32'h06483000
`define INST_TLBFILL        32'h06483400
`define INVTLB_OPCODE       17'h00c93
`define ECODE_INT           6'h00           // 中断也是异常；不能用异常码是否为0判断有无异常
`define ECODE_PIL           6'h01           // load 页无效
`define ECODE_PIS           6'h02           // store 页无效
`define ECODE_PIF           6'h03           // 取指页无效
`define ECODE_PME           6'h04           // 页修改异常
`define ECODE_PPI           6'h07           // 页特权级不合规
`define ECODE_ADE           6'h08           // 本阶段仅实现取指地址错ADEF，子码为0；ADEM由于32位精简指令集架构中，虚拟地址线性平整没有空洞，所以没有ADEM访存地址错（对于虚拟地址合法性的判断）
`define ECODE_ALE           6'h09           // load/store地址非对齐
`define ECODE_SYS           6'h0b           // SYS系统调用异常码
`define ECODE_BRK           6'h0c           // break断点异常
`define ECODE_INE           6'h0d           // 未匹配当前已实现指令的译码
`define ECODE_TLBR          6'h3f           // TLB 重填的架构异常码
`define ESUBCODE_SYS        9'h000          // SYS异常子码，与指令低15位code无关

`define CSR_CRMD    14'h0000
`define CSR_PRMD    14'h0001
`define CSR_ECFG    14'h0004
`define CSR_ESTAT   14'h0005
`define CSR_ERA     14'h0006
`define CSR_BADV    14'h0007
`define CSR_EENTRY  14'h000c
`define CSR_TLBIDX  14'h0010
`define CSR_TLBEHI  14'h0011
`define CSR_TLBELO0 14'h0012
`define CSR_TLBELO1 14'h0013
`define CSR_ASID    14'h0018
`define CSR_TLBRENTRY 14'h0088 
`define CSR_DMW0    14'h0180
`define CSR_DMW1    14'h0181
`define CSR_SAVE0   14'h0030
`define CSR_SAVE1   14'h0031
`define CSR_SAVE2   14'h0032
`define CSR_SAVE3   14'h0033
`define CSR_TID     14'h0040
`define CSR_TCFG    14'h0041
`define CSR_TVAL    14'h0042
`define CSR_TICLR   14'h0044

// 教材7.3.4：写这些CSR可能改变中断是否发生、某一路中断是否允许响应或全局是否允许响应。
// 在写入尚未生效时，ID需暂停，等CSR更新后再判断中断；这里直接检查CSR编号，
// 不再细分写掩码是否真的修改了相关位，也不把尚未写入的状态提前传给ID使用。
// TCFG控制定时器，TICLR清除定时器中断，因此写它们也可能改变中断判断结果。
`define CSR_INT_RELATED(num) (((num) == `CSR_CRMD) || ((num) == `CSR_ECFG) || \
                              ((num) == `CSR_ESTAT) || ((num) == `CSR_TCFG) || \
                              ((num) == `CSR_TICLR))

// 教材9.3.1：这些CSR的写入会改变取指所用的MMU状态，后续指令需要取消重取。
`define CSR_MMU_RELATED(num) (((num) == `CSR_CRMD) || ((num) == `CSR_ASID) || ((num) == `CSR_DMW0) || ((num) == `CSR_DMW1))
// TLBSRCH在EX读取ASID/TLBEHI，需等待前面的软件写入或TLBRD更新到WB完成。
`define CSR_TLBSRCH_RELATED(num) (((num) == `CSR_ASID) || ((num) == `CSR_TLBEHI))

`endif
