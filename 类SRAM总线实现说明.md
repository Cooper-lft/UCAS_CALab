# exp14 类 SRAM 接口设计说明

## 1. 设计概述

exp14 在 exp13 五级流水线的基础上，将指令和数据存储器接口改为类 SRAM 接口，使处理器支持请求接收和数据返回延迟可变的访存过程。

处理器保留 IF、ID、EX、MEM、WB 五级流水线及原有 CSR、异常提交和调试接口。取指请求由 IF 模块内的 pre-IF 逻辑生成；数据请求由 EX 级生成，访存完成状态在 MEM 级处理。各级通过 `valid`、`readygo` 和 `allowin` 实现流水控制。

指令口和数据口各支持一笔未完成事务，两路接口可并行工作。重定向采用寄存目标后再发起请求的方式；已取消请求的响应接收完毕后，方可请求新目标。exp14 的顶层接口不包含 AXI，AXI 转接桥在后续实验中实现。

| 模块 | 主要功能 |
|---|---|
| `mycpu_top.v` | 类 SRAM 端口、流水级互连、复位和调试接口 |
| `IF_stage.v` | 取指请求、指令返回缓存、ADEF、取指取消和重定向 |
| `ID_stage.v` | 译码、数据相关检测、前递选择和转移控制 |
| `EX_stage.v` | 运算、数据地址生成、ALE 检测及请求握手 |
| `MEM_stage.v` | 访存完成等待、返回数据处理及前递输出 |
| `WB_stage.v`、`csr.v` | 寄存器写回、CSR 访问、异常和 ertn 提交 |
| `mycpu.vh` | 流水总线位宽、异常与 CSR 定义 |

## 2. 接口规范与运行条件

### 2.1 类 SRAM 接口

顶层设置 `inst_sram_*`、`data_sram_*` 两组接口，信号定义如下。

| 信号 | CPU 方向 | 定义 |
|---|---|---|
| `req` | 输出 | 请求有效 |
| `wr` | 输出 | 读写类型，0 为读，1 为写 |
| `size[1:0]` | 输出 | 访问宽度，00 为字节，01 为半字，10 为字 |
| `wstrb[3:0]` | 输出 | 写字节选通 |
| `addr[31:0]` | 输出 | 字节地址 |
| `wdata[31:0]` | 输出 | 写数据 |
| `addr_ok` | 输入 | 请求接收允许 |
| `data_ok` | 输入 | 读数据返回或写事务完成 |
| `rdata[31:0]` | 输入 | 读返回数据 |

在时钟上升沿，`req && addr_ok` 为 1 表示请求被接收。`addr_ok` 的生成不依赖 `req`。写请求的地址、属性、字节选通和写数据在该边沿一并接收。

请求接收与事务完成分别处理。对已接收且尚未完成的请求，上升沿采样到 `data_ok=1` 表示响应完成；读事务同时接收 `rdata`，写事务确认写入完成。

响应通路不设 CPU 接收允许信号。处理器在响应到达时完成数据使用、缓存或丢弃。下游流水级阻塞不影响外部响应的接收。

请求被接收前，类 SRAM 接口允许调整或撤销请求；请求被接收后，CPU 可撤下 `req`。后续 AXI 桥应单独满足 AXI VALID 等待 READY 期间的有效载荷稳定要求。

取指口固定输出 `wr=0`、`size=2'b10`、`wstrb=0`、`wdata=0`。

### 2.2 默认运行条件

本设计采用以下接口和系统条件：

1. CPU 与类 SRAM 接口工作于同一时钟域。
2. 每个已接收请求对应一次响应，无重复响应及无对应请求的响应；写事务也返回 `data_ok`。
3. 新请求的接收与其自身响应不在同一个上升沿完成。上一笔响应与下一笔请求允许在同一上升沿交接。
4. 读数据在响应采样沿满足时序要求；字节、半字数据保留在地址指定的字节通道中。
5. 外部请求接收和响应延迟可变。处理器不设置超时机制，持续运行以外部最终接收请求并返回响应为前提。
6. 系统复位同步清除 CPU 和外部未完成事务状态，并保持足够时钟使内部复位生效。CPU 单独复位而外部保留旧事务的情况不在支持范围内。
7. 已实现异常在 IF、ID、EX 级检测，按指令顺序在 WB 级提交。MEM 级不新增异常；本实验不处理总线错误、访问权限错误和超时异常。

## 3. 流水线控制与事务分配

### 3.1 控制信号

| 信号 | 含义 |
|---|---|
| `valid` | 本级保存有效指令记录 |
| `readygo` | 本级处理完成，能够向下一级提供记录 |
| `to_next_valid` | 向下一级提供的记录有效 |
| `allowin` | 本级能够接收新记录 |

记录进入下一级的条件为输出有效与下一级接收允许同时成立。`valid` 与结果就绪分别表示：指令记录可以已经占据流水级，而本级操作尚未完成。

组合控制信号根据当前寄存器和接口输入生成，流水寄存器在上升沿更新。本文“响应周期”指 `data_ok` 及读数据在接收沿前有效的周期。

### 3.2 事务与流水级的对应关系

| 流水位置 | 任务 | 完成条件 |
|---|---|---|
| pre-IF | 发出取指请求 | 请求被接收，或生成 ADEF 记录 |
| IF | 获取指令码 | 本拍响应有效、已有缓存或本条为 ADEF |
| EX 中的正常 load/store | 发出数据请求 | 请求被接收 |
| MEM 中的正常 load/store | 等待访存完成 | 本拍响应有效或已保存完成状态 |

取指请求被接收时，IF 同步保存 PC 并置 `IF_valid`。数据请求被接收时，对应记录同步从 EX 进入 MEM。请求与记录的交接采用同一接收沿，pre-IF 和 EX 均不另设请求已接收状态寄存器。

## 4. 取指设计

### 4.1 状态寄存器

| 寄存器 | 功能 |
|---|---|
| `IF_valid` | IF 指令或异常记录有效标志 |
| `pc`、`IF_adef` | 当前记录的 PC 和 ADEF 标志 |
| `inst_buf_valid`、`inst_buf_data` | 已返回指令的缓存有效位和数据 |
| `IF_cancel_pending` | 已取消请求的响应等待标志 |
| `redirect_pending`、`redirect_pc` | 尚未完成请求的重定向标志和目标地址 |

IF 的状态由上述寄存器组合表示，包括空闲、等待指令返回、指令已缓存、ADEF 记录和取消响应等待。重定向目标独立保存，可在等待旧响应期间更新。

### 4.2 请求和流水控制

```verilog
assign IF_allowin = !IF_valid || IF_readygo && ID_allowin;
assign IF_readygo = (IF_adef || inst_buf_valid || inst_sram_data_ok)
                    && !IF_cancel_pending;
assign IF_to_ID_valid = IF_valid && IF_readygo && !IF_cancel && !reset;

assign pre_IF_req_allowed = !reset && IF_allowin && !IF_cancel &&
                            !IF_cancel_pending &&
                            (!br_stall || redirect_pending);
assign inst_sram_req = pre_IF_req_allowed && !nextpc_adef;

assign to_IF_valid = (inst_sram_req && inst_sram_addr_ok) ||
                     (pre_IF_req_allowed && nextpc_adef);
```

pre-IF 仅在 IF 可接收时发出请求。地址握手成功后，`IF_valid` 置位，`pc` 保存被接收的地址。指令未返回期间，`IF_readygo=0`、`IF_allowin=0`，请求停止。

`to_IF_valid` 表示可建立 IF 记录，来源包括正常地址握手和 ADEF 检测。pre-IF 无独立有效位，完成条件直接用于生成 `to_IF_valid`。

`pc` 和 `IF_adef` 仅在 `IF_allowin && to_IF_valid` 时更新，保持请求地址与指令记录对应。

请求条件各项作用如下。

| 条件 | 作用 |
|---|---|
| `!reset` | 复位期间禁止请求 |
| `IF_allowin` | 保证新记录能在请求接收沿进入 IF |
| `!IF_cancel` | 取消周期禁止请求 |
| `!IF_cancel_pending` | 旧响应处理结束前禁止请求 |
| `!br_stall || redirect_pending` | 暂停未确定转移后的普通取指，允许请求已保存的目标 |

正常响应到达且 ID 可接收时，允许同一上升沿将当前指令送入 ID，并接收下一笔取指请求。已有缓存的指令流出时同样允许接收新请求。交接沿清除旧缓存有效位，新记录随后等待自身响应。

### 4.3 返回数据处理

```verilog
assign IF_wait_data = IF_valid && !IF_adef && !inst_buf_valid;
```

`IF_wait_data` 表示 IF 保存正常取指记录且尚未缓存指令码。其有效范围包含响应到达周期，因此可与 `inst_sram_data_ok`、`IF_readygo` 同时为 1。

正常响应到达时，按 ID 接收状态处理：

- ID 可接收：指令码直接由 `inst_sram_rdata` 提供，在接收沿进入 ID。
- ID 不可接收：接收沿保存 `inst_buf_data`，置 `inst_buf_valid`，后续从缓存提供指令码。

缓存接收条件使用 `IF_wait_data && inst_sram_data_ok`，并受取消状态限制。`IF_wait_data` 不附加 `!inst_sram_data_ok` 条件。指令流出、取消或缓存置有效后，相应等待状态结束。

指令码优先选择有效缓存。缓存有效位在记录流出或取消时清除，缓存数据寄存器的残留值由有效位屏蔽。

### 4.4 取指地址异常

`nextpc[1:0]` 非零时生成 ADEF。该路径不访问 RAM，直接建立包含错误 PC 和 ADEF 标志的 IF 记录，指令码置零。`IF_adef` 使本级就绪，异常记录随流水线传至 WB 提交。

ADEF 记录的建立仍受请求允许条件约束。若存在已取消请求的未完成响应，先处理该响应，再建立目标记录。

## 5. 取指取消与重定向

### 5.1 取消条件

```verilog
assign pipeline_flush = wb_ex || ertn_flush;
assign IF_cancel = pipeline_flush || br_taken_cancel;
```

ID 中 `br_taken_cancel=br_taken`。异常提交、ertn 返回和实际发生的分支转移均取消旧 IF 记录；未发生转移的条件分支不产生取消。

取消周期屏蔽 `IF_to_ID_valid`，在上升沿清除 `IF_valid` 和缓存有效位。取消优先于普通流入和下游阻塞。

### 5.2 未完成响应处理

| 取消时的状态 | 处理方式 |
|---|---|
| 请求未被接收 | 撤销请求，保存重定向目标 |
| 正常请求已接收，响应未返回 | 清除 IF 记录，置 `IF_cancel_pending` |
| 指令已缓存 | 清除 IF 记录和缓存有效位 |
| 取消与响应同拍 | 丢弃该响应，清除响应等待标志 |
| 已在等待取消响应 | 保持等待状态，按新重定向更新目标 |

`IF_cancel_pending` 的更新优先级为：复位清零、响应到达清零、取消未完成请求时置位、保持。取消与响应同拍时，响应等待标志保持清零。

取消后 `IF_valid=0`，即使 `IF_readygo=0`，`IF_allowin` 仍为 1。因此，响应等待期间的请求禁止由 `!IF_cancel_pending` 独立控制。

### 5.3 重定向目标保存

目标地址按以下优先级选择：

```verilog
assign nextpc = (wb_ex)            ? ex_entry :
                (ertn_flush)       ? ertn_entry :
                (br_taken)         ? br_target :
                (redirect_pending) ? redirect_pc : seq_pc;
```

重定向周期不发请求。在该周期结束的上升沿，清除旧 IF 记录，置 `redirect_pending`，将 `nextpc` 保存至 `redirect_pc`。后续使用保存的地址请求目标指令。

| 时段 | 操作 |
|---|---|
| 周期 N | 产生重定向，禁止请求和旧指令输出 |
| 周期 N 结束的上升沿 | 保存目标，取消旧记录，必要时设置响应等待标志 |
| 周期 N+1 起 | 无旧响应等待时，请求保存的目标 |
| 目标地址握手成功 | 保存目标 PC，建立 IF 记录，清除 `redirect_pending` |

请求未被接收时，目标地址继续保留；目标为 ADEF 时，在异常记录建立后清除 `redirect_pending`。新的重定向覆盖尚未完成请求的目标，同拍优先级为 `wb_ex > ertn_flush > br_taken`。

若有旧响应待处理，则先等待并丢弃。响应到达周期内 `IF_cancel_pending` 仍为 1，在接收沿清零，下一周期允许请求目标。

本设计统一采用目标寄存后请求的时序。即使 IF 为空且外部可立即接收，目标请求也至少延后一周期。该处理用于简化旧记录取消、新记录建立及请求接收的优先级；属于实现选择，非类 SRAM 接口的协议要求。

## 6. 数据访存设计

### 6.1 请求条件与 EX 控制

```verilog
assign EX_request_allowed = EX_valid && !reset && !EX_has_exception &&
                            !mem_ex && !ertn_in_MEM && !pipeline_flush;
assign EX_data_sram_req = EX_request_allowed && EX_mem_en && MEM_allowin;

assign EX_readygo = EX_has_exception ||
                    (EX_mem_en ? (EX_data_sram_req && EX_data_sram_addr_ok) :
                     (!EX_is_div || div_done || div_result_valid));
```

正常 load/store 仅在 MEM 可接收且异常条件允许时发起请求。请求被接收后，所属指令在同一上升沿进入 MEM。

自身异常记录直接就绪，不发起数据请求。普通运算沿用原处理方式；除法沿用结果等待和缓存逻辑。`EX_request_allowed` 同时用于除法启动，`MEM_allowin` 仅限制数据请求。

### 6.2 MEM 完成等待

EX→MEM 总线携带 `mem_wait`，发送值为 `EX_mem_en && !EX_has_exception`，在 MEM 中解包为 `MEM_mem_wait`。该位为 1 表示本记录对应一笔需要等待响应的正常访存，包含 load 和 store；普通指令及未发请求的异常记录为 0。

```verilog
assign MEM_readygo = !MEM_mem_wait || mem_done || MEM_data_sram_data_ok;
assign MEM_to_WB_valid = MEM_valid && MEM_readygo && !pipeline_flush;
assign MEM_read_data = (mem_done) ? mem_rdata_buf : MEM_data_sram_rdata;
```

load 等待读数据返回，store 等待写完成响应。`MEM_sel_rf_res` 仅选择结果来源，不能用于代替 `MEM_mem_wait`，否则无法覆盖 store。

响应到达且 WB 可接收时，记录直接流出。WB 阻塞时，保存 `mem_done` 和 `mem_rdata_buf`，保持完成状态及读数据。流出、接收新记录或清空时清除缓存状态。当前 WB 恒可接收，MEM 仍按完整的反压接口实现。

数据口允许在同一上升沿完成上一笔响应、将 MEM 记录送入 WB，并接收下一笔请求，每路未完成事务数不超过一笔。

### 6.3 访问宽度与地址

`ID_mem_size`、`EX_mem_size`、`MEM_mem_size` 统一采用类 SRAM 编码。ID 译码、ALE 判断、写数据生成和读数据处理使用相同定义。

| 访问 | 编码 | 对齐要求 | 写选通示例 |
|---|---|---|---|
| 字节 | 00 | 无 | 地址低两位 10：`0100` |
| 半字 | 01 | `addr[0]=0` | 地址低两位 10：`1100` |
| 字 | 10 | `addr[1:0]=00` | `1111` |

数据地址使用完整 `EX_alu_res`。字节写将源低 8 位复制至四个通道，半字写将源低 16 位复制至两个半字通道，以 `wstrb` 选通。读数据依据保存的地址低位选择字节或半字，再进行符号扩展或零扩展。

ALE 在 EX 发请求前检测。字访问检查低两位，半字访问检查最低位；发生 ALE 时禁止请求，完整错误地址传至 WB，用于更新 BADV。无效请求周期的地址和属性由 `req` 屏蔽。

## 7. 数据相关与转移控制

### 7.1 MEM 前递

```verilog
assign load_in_MEM = MEM_valid && MEM_sel_rf_res &&
                     MEM_mem_wait && !MEM_has_exception;
assign ms_forward_ready = MEM_to_WB_valid && !MEM_has_exception;
```

`MEM_sel_rf_res=1` 时选择 load 结果，为 0 时选择 EX 传来的结果。`MEM_valid` 表示记录有效，`ms_forward_ready` 表示正常结果可用于前递；前递不要求 WB 在本拍实际接收。

MEM 前递使能采用 `ms_forward_ready`。MEM 中存在未完成 load，且其非零目的寄存器与 ID 实际使用的 rj、rk 或 rd 匹配时，`mem_load_hazard` 阻塞 ID，防止读取旧的 WB 或寄存器堆值。

EX 为空时，即使 MEM 阻塞，`EX_allowin` 仍可有效。因此，操作数相关通过 ID 的 `readygo` 单独控制。原有 EX load-use、CSR 返回值和中断相关 CSR 更新等待逻辑保留。

### 7.2 转移指令

ID 中转移指令尚不能发射时，`br_stall` 置位，暂停普通取指。其范围包括条件分支、jirl、b 和 bl，等待原因包含操作数未就绪及 EX 阻塞。

`br_taken` 仅在指令有效、本级就绪、EX 可接收且本条无异常时生效。`br_taken_cancel` 与其相同。

条件分支比较和 jirl 目标计算沿用 WB 前递及寄存器堆通路。存在 EX/MEM 相关时，分支等待相关指令到达 WB，不使用 EX/MEM 直接前递。

## 8. 异常、复位与流水总线

### 8.1 数据事务的异常约束

load 和 store 采用相同的严格请求条件：自身无异常，MEM 无较老异常或 ertn，WB 无异常或返回冲刷。

在第 2.2 节规定的异常模型下，正常数据请求被接收后，其所属记录不再被较老异常或 ertn 取消。因此，数据口不设置取消响应等待状态。增加 MEM 晚检测异常或总线错误处理时，应重新设计数据事务的取消与响应处理。

IF 中的路径取消允许发生在取指请求接收之后，故指令口单独设置 `IF_cancel_pending`。

### 8.2 复位

内部 `reset` 由 `resetn` 寄存生成。两路对外 `req` 另与原始 `resetn` 相与，在内部复位更新前屏蔽外部请求。各控制状态在内部复位生效时清除。

### 8.3 流水总线

| 总线 | 位宽 | 内容或变化 |
|---|---:|---|
| IF→ID | 65 | PC、指令码、ADEF |
| ID→EX | 250 | 保留原字段，统一 `mem_size` 编码 |
| EX→MEM | 196 | 原总线追加一位 `mem_wait` |
| MEM→WB | 189 | 保留结果、CSR 和异常字段 |

总线定义、打包和解包保持一致。完整有效地址独立传至 WB，供异常处理使用。

## 9. 时序选择与性能影响

| 设计选择 | 作用 | 性能影响 |
|---|---|---|
| 每路一笔未完成事务 | 限定请求与响应配对范围 | 等待期间不继续发出同路请求 |
| 重定向目标寄存后请求 | 分离旧记录取消和新记录建立 | 无旧事务时仍延后一周期请求 |
| 取消响应接收完毕后恢复取指 | 使用单个标志管理旧响应 | 重定向延迟受旧响应延迟影响 |
| 排空标志在响应沿清除 | 简化排空结束条件 | 排空响应周期不发新请求 |
| load/store 严格请求门控 | 避免数据事务取消 | 限制访存提前发起 |
| 分支使用 WB/寄存器堆操作数 | 沿用原有分支通路 | EX/MEM 相关分支需等待 |

正常取指和数据事务均支持响应完成与下一请求接收同拍。上述重定向时序限制不影响正常事务交接。

## 10. 验证要求与实现状态

### 10.1 检查条件

复位及接口行为满足第 2 节约束时，应满足以下条件：

1. 各接口已接收请求数减已完成响应数为 0 或 1；取消不减少该计数，丢弃响应计为事务完成。
2. 取指请求接收与 PC 保存同步，数据请求接收与 MEM 记录建立同步。
3. 有效缓存的数据在消费或取消前保持。
4. 取消周期不提交旧 IF 记录，不发新取指请求。
5. 已缓存记录取消，以及取消与响应同拍，均不遗留响应等待标志。
6. 已接收数据事务的 MEM 记录在响应完成前不被较老异常或 ertn 清除。
7. 未就绪 load 的相关指令保持阻塞，无关指令按实际源寄存器使用情况判断。
8. ADEF、ALE 不产生非法存储器请求，异常记录正常传至 WB。

### 10.2 测试范围

| 类别 | 测试内容 |
|---|---|
| 请求握手 | 地址延迟接收、响应延迟、请求不重复、正常同拍交接 |
| 返回缓存 | ID/WB 阻塞、单周期响应、缓存保持与清除 |
| 取消与重定向 | 未接收、等待返回、已缓存、取消与响应同拍、目标延迟接收、连续重定向及优先级 |
| 数据相关 | load→ALU/store/branch/jirl、多个同名目的寄存器、分支等待时 IF 为空 |
| 数据访问 | store 完成等待、字节通道、半字通道、符号扩展及零扩展 |
| 异常与长停顿 | ADEF、ALE/BADV、年轻 store 抑制、ertn、除法结果缓存、CSR 和计时器中断 |

定向测试位于 `prj5/tests`，运行脚本位于 `prj5/scripts`。从 `ca_lab` 根目录执行：

```powershell
& ./prj5/scripts/run_unit.ps1 -Test if_handshake
& ./prj5/scripts/run_unit.ps1 -Test mem_handshake
& ./prj5/scripts/run_unit.ps1 -Test core_hazards
& ./prj5/scripts/run_unit.ps1 -Test core_exceptions
```

脚本默认读取 `prj5/exp14/myCPU`。核心定向测试采用测试除法模型，完整 SoC 仿真采用真实 IP。

### 10.3 验证状态

历史验证记录位于 `prj5/docs/exp14-progress.md`，输出位于 `output/project5/exp14`。现有记录和综合产物对应较早的 IF 版本。

当前 IF 的正常同拍请求条件和代码布局已有调整，需对最终源码重新执行定向测试、无/短/长延迟 SoC 回归及综合实现，上板结果另行记录。本次文档修订未执行上述验证。

源码一致性说明：`IF_stage.v` 请求条件附近的旧注释仍含 `!IF_wait_data`，实际请求表达式已无该项；取指控制以第 4.2 节所列逻辑为准。
