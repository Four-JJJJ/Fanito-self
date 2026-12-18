# Fanito 数据源审计清单

2026-12-16 按实现和 [本机只读夹具](../FanitoTests/Fixtures/Mac15,9.json) 核对。面板、菜单栏和提醒共用 [SystemSampler](../Fanito/Services/SystemSampler.swift) 的采样结果，由 [SystemMonitor](../Fanito/Services/SystemMonitor.swift) 管理刷新和历史。快照里的各项可能采自不同时间，刷新界面时会复用尚未到期的读数。

评级沿用原清单。A 表示公开 API，B 表示系统接口或系统头文件，C 表示私有接口或未公开的属性，D 表示根据读数计算。C 类数据可能因机型或系统版本而缺失。

## 1. 系统区块

[面板](../Fanito/Views/Panel/SystemSection.swift) 提供六个可排序、可隐藏的系统区块。CPU 显示各核心当前负载，内存显示各类用量，GPU、网络和存储显示近期变化，电源区块显示电量和功率流向。

| 数据 | 来源 | 评级 | 口径与限制 | Mac15,9 · macOS 27.2.1 的实录来源 |
| --- | --- | --- | --- | --- |
| CPU 总占用率、每核心占用率 | [host_processor_info](https://developer.apple.com/documentation/kernel/1502854-host_processor_info) 的 `PROCESSOR_CPU_LOAD_INFO` | A/D | 相邻两次采样的非空闲 tick 增量占总增量的比例。首次没有差值时标为不可用。 | 未录制 |
| 核心分组 | `IODeviceTree:/cpus` 的 `cluster-type`、`logical-cpu-id` | C | 按 `cluster-type` 划分超级核、性能核和能效核：M5 起 `P` 是超级核、`M` 是性能核，之前 `P` 是性能核，`E` 始终是能效核。只有一种核或读不到时按核心编号显示。 | 未录制 |
| CPU 实际频率 | 私有的 IOReport：`CPU Stats → CPU Complex Performance States` 各簇的档位驻留时间；`pmgr` 的 `voltage-states*-sram` 频率表 | C/D | 和 CPU 占用一起读，CPU 区块隐藏且菜单栏、设置和提醒都不需要 CPU 时不读；启动或唤醒后第二次采样才有数。每个簇取相邻两次采样之间不空闲档位（除去 IDLE、DOWN、OFF）的驻留时间，对频率表加权平均；整段空闲时沿用该簇上一次的值。频率表按数量级换算单位（M1–M3 是 Hz，M4 起是 kHz）。能效核读 1 号表，性能核读 5 号表，M5 起的候选表号来自公开社区资料，本机未实测；档位数和表长对不上的簇不显示频率，不猜。核心按设备树的 `cluster-type` 和 `cluster-id` 对应到簇，同类簇按 `cluster-id` 排序依次叫 PCPU、PCPU1……。CPU 区块标题显示最快那类核心按活跃时间加权的平均频率，悬停核心显示所在簇的频率和最高频率，降频时频率数字随降频状态变色。Intel 不显示。GPU 频率暂不显示：M3 上 GPU 有 15 档，频率表只有 13 档，对应关系没有查实。 | 未录制 |
| 内存总量、已用量 | [ProcessInfo](https://developer.apple.com/documentation/foundation/processinfo) 的 `physicalMemory` 和 [host_statistics64](https://developer.apple.com/documentation/kernel/1502863-host_statistics64) 的 `HOST_VM_INFO64` | A/D | 已用量取总量减去 `(free_count + external_page_count) × 页大小`，最低为 0。提醒使用已用量占总量的比例。 | 未录制 |
| 联动内存、压缩内存、App 内存 | `wire_count`、`compressor_page_count` 和已用量 | A/D | 前两项分别乘以页大小。App 内存由已用量扣除前两项估算，最低为 0。 | 未录制 |
| 内存压力 | `sysctl kern.memorystatus_vm_pressure_level` | C | 独立于内存使用率。警告或严重时，面板将内存数字标红。 | 未录制 |
| GPU 利用率 | `IOAccelerator → PerformanceStatistics → Device Utilization %`，没有时用 `GPU Activity(%)` | C | 多个设备取最高读数。跳过 `AGCInfo.poweredOffByAGC` 不为 0 的加速器（双显卡机型休眠的独显统计是陈旧的）；两个键都没有的加速器直接跳过，不当 0。全部读不到时显示空缺。 | 未录制 |
| 主网络接口 | [System Configuration](https://developer.apple.com/documentation/systemconfiguration) 的 `SCDynamicStore`、`if_nametoindex` | A/B | 优先选择 IPv4 的 `PrimaryInterface`，缺失时查 IPv6。仅统计该接口，忽略回环和未运行的接口。 | 未录制 |
| 下载、上传速率 | `sysctl NET_RT_IFLIST2` 返回的 `ifi_ibytes`、`ifi_obytes` | B/D | 字节增量除以经过时间。接口名或索引变化时重建基线。单次读取失败时标记不可用，保留最后一次有效计数与时间。接口可用且计数不变才是零流量。 | 未录制 |
| 启动卷容量 | 总量取 `statfs("/")` 的 `f_blocks × f_bsize`，可用量取 `URLResourceValues.volumeAvailableCapacityForImportantUsage` | A/B/D | 可用量与访达口径一致，含可清除空间；读不到时回落到 `statfs` 的 `f_bavail × f_bsize`。总量与可用量之差为已用量。磁盘空间提醒只看启动卷。 | 未录制 |
| 磁盘读写速率 | `IOBlockStorageDriver → Statistics` 的 `Bytes (Read)`、`Bytes (Write)` | C/D | 按设备的注册表 ID 分别计算读写速率，再合计。新设备先建立基线，读取中断后从该设备上次有效读数计算。外接盘也可能计入。 | 未录制 |
| 各应用 CPU 占用 | `/bin/ps` 的 pid、pcpu、comm | B/D | 近期平均，每核心 100%，按整机逻辑核数折算。同一批次的前五名和其余进程一起计算。 | 未录制 |

## 2. 电源、温度与风扇

| 数据 | 来源 | 评级 | 口径与限制 | Mac15,9 · macOS 27.2.1 的实录来源 |
| --- | --- | --- | --- | --- |
| 电量、充电状态、剩余时间 | [IOKit Power Sources](https://developer.apple.com/documentation/iokit/kiopscurrentcapacitykey) | A/D | 只取类型为内置电池（`kIOPSInternalBatteryType`）的电源，接 UPS 时不会把 UPS 当电池；没有内置电池就不显示电量。用其当前容量和最大容量计算百分比。剩余时间为负时按未知处理。 | 未录制 |
| 外接电源、循环次数 | `AppleSmartBattery` 的 `ExternalConnected`、`CycleCount` | C | 取决于硬件提供的属性。没有内置电池的 Mac 视为一直接着电。 | 未录制 |
| 电池健康度 | `system_profiler -json -timeout 5 SPPowerDataType` 的 `sppower_battery_health_maximum_capacity` | C | 电源悬浮提示显示系统报告的最大容量百分比。仅在实时显示读数且有内置电池时后台查询，正常每小时刷新一次。系统未提供有效百分比时隐藏该行，至少 5 分钟后再试，不用满充容量与设计容量的比值估算。 | 未录制 |
| 整机功耗、适配器输入功率 | `PowerTelemetryData` 的 `SystemLoad`、`SystemPowerIn`；没有 `SystemLoad` 时读 SMC 的 `PSTR` | C/D | 遥测值从毫瓦换算为瓦，笔记本优先用它。`PSTR`（Mac mini、Mac Studio、iMac、Mac Pro 等没有电池遥测的机型）按类型解码：`flt`、整数、`ioft`（48.16 定点）以及位数能对上 16 位的 `spXY`、`fpXY`，只接受 0.5–500 W 的值，其余按读不到处理。菜单栏的功耗取整机负载。适配器输入功率仍只来自电池遥测。 | PSTR 可读，电池遥测未录制 |
| 电池功率 | `Voltage`、`InstantAmperage` | C/D | 电压和电流分别换算为伏和安后相乘，正数表示电池充电，负数表示电池供电。 | 未录制 |
| 电池温度 | `AppleSmartBattery.Temperature` 或电池包、电池的 `BatteryData.Temperature` | C/D | 仅接受 1 到 10000 的整数，除以 100 得摄氏度。布尔、零值与哨兵值不能参与控制。其他机型量纲为推断，未核实。 | 未录制 |
| 降频状态 | `notify_get_state` 读 `kOSThermalNotificationPressureLevelName`（`libkern/OSThermalNotification.h`） | B | 与 `powermetrics` 的 pressure level 同一口径：正常、中度、重度、Trapping、Sleeping。从中度起视为降频，温度区标题里中度标橙、重度及以上标红；降频时圆点向外扩散，程度越重越快，系统开了「减弱动态效果」就改成静止光圈。读不到时不显示。只反映因温度而起的限频，低电量模式等主动限速不算在内。 | 未录制 |
| CPU、GPU 温度 | [SensorBridge](../Fanito/Services/SensorBridge.m) 的 IOHID 温度服务和 [SMC 读取器](../Fanito/Services/SMCSensorReader.swift) | C/D | 按 CPU、GPU 分组，对 10–120°C 的有效读数分别求平均（满载时 105°C 以上的读数也要算进去）。CPU 按顺序取第一个有读数的来源：IOHID 的 `pACC/eACC MTR Temp`；按 `machdep.cpu.brand_string` 的芯片代际（M1 到 M6、A18 Pro）选用的那一套 SMC 键；Intel 自己的键；最后是仅 Apple 芯片可用、与代际无关的 IOHID `PMU tdie*` 平均值；满载时它比 CPU 键表的平均值低 10 °C 以上（M3 Max 实测满载 60.7 °C 对 73.3 °C），所以只在本代键表读不到时才用。各代键名含义不同，不会混用。未知 Apple 芯片使用 PMU tdie 估算 CPU，自动发现的 Tg 键仅供显示 GPU。MTR CPU、tdie、GPU 的发现状态分别记录：只有 MTR CPU 与 GPU 都找到才停止探测；只有 tdie 或缺 GPU 的机型约每 5 分钟重新探测一次，tdie 不会顶替 MTR 的发现状态。每次采样把实际采用的来源（如 `HID MTR`、`SMC M5 table`、`PMU tdie`）和参与平均的传感器随快照保存，诊断报告的「当前读数」里显示。 | SMC M3 表，CPU 16 键，GPU 8 键 |
| SSD 温度 | NVMe SMART 的 `TEMPERATURE`；失败时 Apple 芯片取 IOHID `NAND CH*` 平均，Intel 取 SMC `TH0A` 到 `TH9V` 一类的键 | C/D | SMART 只读内置盘（`Protocol Characteristics` 的 `Physical Interconnect Location` 为 `Internal`）；内置盘全部读失败就算失败、走兜底与过期处理，不会改用外置盘驱动风扇曲线，只有完全没有内置 NVMe 时才读外置盘（不缓存）。按开尔文换算，只接受 10–120°C，读成功但温度无效（如 0 K）按失败处理。只有内置且有本次会话设备标识的 SMART 读数可调速。外置、未知和无身份的兜底只显示，换盘需重新确认。失败后不以缓存替代历史点。 | 未录制 |
| 风扇转速和范围 | SMC 的 `FNum`、`FxAc`、`FxMn`、`FxMx` | C | 逐台读取实际转速，同一轮检查硬件范围和类型，fpe2 保留四分之一转。实际转速必须是有限值且小于 100000，否则跳过该风扇。无风扇或读不到时可能没有读数。SMC 返回「键不存在」的键 60 秒内不再读，之后允许重试（开机和唤醒时偶发的瞬时错误不会让键永久失效）。 | FNum 为 2，左右扇 Ac、Mn、Mx 为 flt |
| 目标转速 | `FxTg` 或 [FanController](../Fanito/Services/FanController.swift) 计算的目标 | C/D | 自动模式读取系统目标，接管后显示硬件确认的目标；计划值和未生效的目标另行标明。实际转速单独显示。 | F0Tg、F1Tg 为 flt，模式 F0Md、F1Md，Ftst 可读 |

[温度曲线](../Fanito/Models/FanControl/FanCurve.swift) 可选 CPU、GPU、二者中较高的有效温度、SSD 或电池。控制点按摄氏度和百分比设置，每台风扇的 0% 到 100% 对应各自的最低到最高转速。芯片组保留有效数量、均值和最大值。内置和新建曲线使用最热，已有自定义和手调曲线迁移为平均。升速每秒最多 10 个百分点，降速每秒最多 2.5 个百分点，最多累计 2 秒，降温滞后 2°C。芯片热点达到 90°C 或系统热压力达到中度时可直接升至曲线值。这些参数尚待真机校准。

读取数据无需安装控制服务。预设和手动调速由 [后台服务](../FanitoHelper/FanitoHelperService.swift) 写入硬件。预设按来源采集时间计算 30 秒缺温截止，重复帧不延长。手动和预设都由控制回路续租，服务独立检查系统热压力、已验证热点和风扇故障。睡眠前服务也会尝试交还，完整唤醒后预设要等新读数才能重新接管。手动模式的定时交还从接管成功后开始，睡眠期间暂停。

## 3. 菜单栏、历史与提醒

- [菜单栏](../Fanito/Views/Components/MenuBarStatusLabel.swift) 可同时显示多个读数。转速可选最快、平均或最慢，功耗取整机负载，温度取 CPU 和 GPU 中较高的有效值，这三项小图表最多显示最近 18 个有效点。CPU 柱显示每核心的当前占用，GPU 柱取最近 8 个有效点。内存和启动卷支持已用、可用（总量减已用）及使用率，用量条和用量环表示已用比例。网络和磁盘可单独选方向，无有效差值时显示横线。
- [温度和风扇历史](../Fanito/Views/Panel/TemperatureSection.swift) 按 5 秒合并一次，同一时段保留本轮实际测得的组均值、有效峰值和已知失败标记。未采不等于读取失败，过期或跨帧缓存不入桶。图表可看最近 10 分钟、30 分钟或 1 小时，曲线和风扇柱按样本的真实时间摆放，右端是最新读数，每次采样整体左移一点。悬停读数按图上的时间段取平均，峰值取所选范围内的最高记录。风扇柱高按各风扇在自身转速范围内的百分比取平均。
- GPU、网络、磁盘读写和整机功耗的近期记录只在内存保留约 1 分钟。网络和磁盘图各显示最多 30 个样本。
- [提醒](../Fanito/Services/AlertMonitor.swift) 默认关闭。开启后，CPU 占用率、内存使用率、启动卷使用率和 **CPU 温度** 的默认阈值依次为 85%、90%、90% 和 80°C。连续达到或超过阈值至少 30 秒才发通知，慢速指标越线后会复查，重复使用缓存不能单独确认持续超限。修改某项阈值后仅该项重新计时。低于阈值减 2°C 或 2 个百分点并保持 30 秒才重新布防。每项用固定通知标识，提交失败不占用可选的 5 分钟重复间隔。风扇安全故障独立通知。

## 4. 刷新节奏

下表列出常规目标间隔。传感器读取耗时、手动刷新和窗口切换都会影响实际时间。面板开关不改变采样间隔，打开面板或需要实时读数的设置页时会立即补读一次慢速项。热帧先送达控制器，携带单调采集时间、唤醒代际和帧号。每个来源保留自己的采集凭据与质量。SMART、启动卷、GPU、其他统计分别串行执行，超时不重开线程。额外温控采样跳过 CPU 负载、内存、网络、磁盘读写、GPU 利用率和 CPU 频率，仍观测热压力。

| 工作 | 常规间隔 | 按需调整 |
| --- | --- | --- |
| CPU、内存、网络和磁盘计数、GPU 利用率、风扇转速、降频状态，CPU、GPU 和电池温度 | 可选 0.3、0.5、1、2、5 秒，默认 0.5 秒 | 面板关着也按这个间隔采，具体采集项取菜单栏、「显示」里开着的区块、提醒、历史与控制所需的并集。 |
| CPU 实际频率 | 跟随采样间隔 | 和 CPU 占用一起读。 |
| 主网卡、磁盘与 GPU 设备列表、启动卷容量 | 约 5 秒 | 打开界面或强制刷新时可提前更新。启动卷容量在菜单栏、面板、实时设置页或提醒需要时读。 |
| 电源 | 约 5 秒 | 菜单栏显示温度、功耗时会加快读取。电源读数在面板、实时设置页或菜单栏需要功耗时读。 |
| 预设曲线评估 | 约 2 秒 | 选择 5 秒界面刷新也保留温控节奏。评估时仅在需要改变目标或重新接管时下发。 |
| SSD SMART | 约 5 分钟 | 使用 SSD 温度调速时约 4 秒，切换来源主动读取。 |
| CPU 占用排行（`ps`） | 面板打开时约 2 秒 | 面板关上即停，不在后台读取；下次打开清掉旧排名重新读。在「显示」里关掉「CPU 占用排行」后完全不读。 |

## 5. 本机保存和导出

偏好设置和预设存入 macOS 的 `UserDefaults`。温度与风扇历史约每分钟保存一次，正常退出时有变动会再保存。文件位于 `~/Library/Application Support/com.seaony.Fanito/thermal-history.json`。启动时只载入最近一小时的数据，未运行期间不补采。

历史采用带版本和修订号的快照。无版本和不兼容的缓存记录原因后丢弃，串行写入成功才标记已保存。预设载荷升级为 v2，按项解析，保留已发布的自定义预设 ID。

面板运行时间取自 `ProcessInfo.systemUptime`。[诊断报告](../Fanito/Services/DiagnosticsReport.swift) 和命令行 `--export-diagnostics` 共用格式 3。只导出允许的数值、来源、签名与位置类别、预设编号、决策和崩溃摘要。命令行没有运行中 App 的控制器和内存环。每个进程只保留最近 256 项决策，重复正常帧按 30 秒窗口合并。MetricKit 与主线程卡顿摘要在本机保留 64 条。没有自动上传。分享前请检查报告。

只读传感器夹具（`--export-sensor-fixture`） 保留可枚举的键名、类型、已知数值键的原始字节和温度服务。M3 Max 单帧能证明键可读，无法证明真机控制已验证。本机 2879 个键中，380 个保留数值字节，87 个未取得类型。其余机型推断，未核实。
