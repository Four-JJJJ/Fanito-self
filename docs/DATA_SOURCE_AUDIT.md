# Fanito 数据源审计清单

2026-12-11 按仓库实现核对。面板、菜单栏和提醒共用 [SystemSampler](../Fanito/Services/SystemSampler.swift) 的采样结果，由 [SystemMonitor](../Fanito/Services/SystemMonitor.swift) 管理刷新和历史。快照里的各项可能采自不同时间，刷新界面时会复用尚未到期的读数。

评级沿用原清单。A 表示公开 API，B 表示系统接口或系统头文件，C 表示私有接口或未公开的属性，D 表示根据读数计算。C 类数据可能因机型或系统版本而缺失。

## 1. 系统区块

[面板](../Fanito/Views/Panel/SystemSection.swift) 提供六个可排序、可隐藏的系统区块。CPU 显示各核心当前负载，内存显示各类用量，GPU、网络和存储显示近期变化，电源区块显示电量和功率流向。

| 数据 | 来源 | 评级 | 口径与限制 |
| --- | --- | --- | --- |
| CPU 总占用率、每核心占用率 | [host_processor_info](https://developer.apple.com/documentation/kernel/1502854-host_processor_info) 的 `PROCESSOR_CPU_LOAD_INFO` | A/D | 相邻两次采样的非空闲 tick 增量占总增量的比例。首次没有差值，显示 0。 |
| 核心分组 | `IODeviceTree:/cpus` 的 `cluster-type`、`logical-cpu-id` | C | 按 `cluster-type` 划分超级核、性能核和能效核：M5 起 `P` 是超级核、`M` 是性能核，之前 `P` 是性能核，`E` 始终是能效核。只有一种核或读不到时按核心编号显示。 |
| CPU 实际频率 | 私有的 IOReport：`CPU Stats → CPU Complex Performance States` 各簇的档位驻留时间；`pmgr` 的 `voltage-states*-sram` 频率表 | C/D | 只在面板或需要实时读数的设置页开着时读，关上后丢掉旧样本，重新打开后第二次采样才有数。每个簇取相邻两次采样之间不空闲档位（除去 IDLE、DOWN、OFF）的驻留时间，对频率表加权平均；整段空闲时沿用该簇上一次的值。频率表按数量级换算单位（M1–M3 是 Hz，M4 起是 kHz）。能效核读 1 号表，性能核读 5 号表，M5 起的表号取自开源工具 Stats、mactop 的源码，未实测；档位数和表长对不上的簇不显示频率，不猜。核心按设备树的 `cluster-type` 和 `cluster-id` 对应到簇，同类簇按 `cluster-id` 排序依次叫 PCPU、PCPU1……。CPU 区块标题显示最快那类核心按活跃时间加权的平均频率，悬停核心显示所在簇的频率和最高频率，降频时频率数字随降频状态变色。Intel 不显示。GPU 频率暂不显示：M3 上 GPU 有 15 档，频率表只有 13 档，对应关系没有查实。 |
| 内存总量、已用量 | [ProcessInfo](https://developer.apple.com/documentation/foundation/processinfo) 的 `physicalMemory` 和 [host_statistics64](https://developer.apple.com/documentation/kernel/1502863-host_statistics64) 的 `HOST_VM_INFO64` | A/D | 已用量取总量减去 `(free_count + external_page_count) × 页大小`，最低为 0。提醒使用已用量占总量的比例。 |
| 联动内存、压缩内存、App 内存 | `wire_count`、`compressor_page_count` 和已用量 | A/D | 前两项分别乘以页大小。App 内存由已用量扣除前两项估算，最低为 0。 |
| 内存压力 | `sysctl kern.memorystatus_vm_pressure_level` | C | 独立于内存使用率。警告或严重时，面板将内存数字标红。 |
| GPU 利用率 | `IOAccelerator → PerformanceStatistics → Device Utilization %`，没有时用 `GPU Activity(%)` | C | 多个设备取最高读数。跳过 `AGCInfo.poweredOffByAGC` 不为 0 的加速器（双显卡机型休眠的独显统计是陈旧的）；两个键都没有的加速器直接跳过，不当 0。全部读不到时显示空缺。 |
| 主网络接口 | [System Configuration](https://developer.apple.com/documentation/systemconfiguration) 的 `SCDynamicStore`、`if_nametoindex` | A/B | 优先选择 IPv4 的 `PrimaryInterface`，缺失时查 IPv6。仅统计该接口，忽略回环和未运行的接口。 |
| 下载、上传速率 | `sysctl NET_RT_IFLIST2` 返回的 `ifi_ibytes`、`ifi_obytes` | B/D | 字节增量除以经过时间。接口名或索引变化时重建基线。单次读取失败时显示 0，保留最后一次有效计数与时间。 |
| 启动卷容量 | 总量取 `statfs("/")` 的 `f_blocks × f_bsize`，可用量取 `URLResourceValues.volumeAvailableCapacityForImportantUsage` | A/B/D | 可用量与访达口径一致，含可清除空间；读不到时回落到 `statfs` 的 `f_bavail × f_bsize`。总量与可用量之差为已用量。磁盘空间提醒只看启动卷。 |
| 磁盘读写速率 | `IOBlockStorageDriver → Statistics` 的 `Bytes (Read)`、`Bytes (Write)` | C/D | 按设备的注册表 ID 分别计算读写速率，再合计。新设备先建立基线，读取中断后从该设备上次有效读数计算。外接盘也可能计入。 |
| 各应用 CPU 占用（CPU 占用排行） | `/bin/ps -axww -o pid=,pcpu=,comm=`，环境变量 `LC_ALL=C` | B/D | `ps` 带 setuid root，能读到 WindowServer、Spotlight 这类 root 进程；App 自己用 `proc_pid_rusage` 读不到它们（M3 Max 实测 1644 个进程里有 376 个读不到）。`%cpu` 是系统给各线程的近期平均，每个核心算 100%，除以逻辑核心数换成占整机的比例，和 CPU 区块同一口径。按可执行文件路径里最外层的 `.app` 合并，Chrome、Electron 的 Helper 归到主程序；Spotlight 索引、时间机器、照片分析、WindowServer 和 WebKit 网页进程按名字归组并配说明；其余按可执行文件路径归组。份额条和「其余」那一行都取自同一次 `ps` 读数。CPU 区块的整机占用比份额条多出的部分，主要是 `ps` 列不出的 kernel_task（pid 0）和中断等内核开销（M3 Max 实测约多 6–10 个百分点），这部分不进份额条，也不进排行。标题行先显示应用数，取 `NSWorkspace.runningApplications` 里 `activationPolicy` 为 `regular` 的应用，也就是程序坞里有图标的那些，菜单栏小工具和后台进程不算；后面跟 CPU 区块的整机占用。`ps` 读不到参数的进程只给括号里的名字（如 `(xcodebuild)`），去掉括号后按命令行工具归组。指针停在份额条或展开的列表上时暂停换上新读数，移开后再更新，避免行换位后点到别的应用的「退出」，提示也不会跳成别的应用。 |

## 2. 电源、温度与风扇

| 数据 | 来源 | 评级 | 口径与限制 |
| --- | --- | --- | --- |
| 电量、充电状态、剩余时间 | [IOKit Power Sources](https://developer.apple.com/documentation/iokit/kiopscurrentcapacitykey) | A/D | 只取类型为内置电池（`kIOPSInternalBatteryType`）的电源，接 UPS 时不会把 UPS 当电池；没有内置电池就不显示电量。用其当前容量和最大容量计算百分比。剩余时间为负时按未知处理。 |
| 外接电源、循环次数 | `AppleSmartBattery` 的 `ExternalConnected`、`CycleCount` | C | 取决于硬件提供的属性。没有内置电池的 Mac 视为一直接着电。 |
| 电池健康度 | `system_profiler -json -timeout 5 SPPowerDataType` 的 `sppower_battery_health_maximum_capacity` | C | 电源悬浮提示显示系统报告的最大容量百分比。仅在实时显示读数且有内置电池时后台查询，正常每小时刷新一次。系统未提供有效百分比时隐藏该行，至少 5 分钟后再试，不用满充容量与设计容量的比值估算。 |
| 整机功耗、适配器输入功率 | `PowerTelemetryData` 的 `SystemLoad`、`SystemPowerIn`；没有 `SystemLoad` 时读 SMC 的 `PSTR` | C/D | 遥测值从毫瓦换算为瓦，笔记本优先用它。`PSTR`（Mac mini、Mac Studio、iMac、Mac Pro 等没有电池遥测的机型）按类型解码：`flt`、整数、`ioft`（48.16 定点）以及位数能对上 16 位的 `spXY`、`fpXY`，只接受 0.5–500 W 的值，其余按读不到处理。菜单栏的功耗取整机负载。适配器输入功率仍只来自电池遥测。 |
| 电池功率 | `Voltage`、`InstantAmperage` | C/D | 电压和电流分别换算为伏和安后相乘，正数表示电池充电，负数表示电池供电。 |
| 电池温度 | `AppleSmartBattery.Temperature` 或电池包、电池的 `BatteryData.Temperature` | C/D | 原始值除以 100 得摄氏度。 |
| 降频状态 | `notify_get_state` 读 `kOSThermalNotificationPressureLevelName`（`libkern/OSThermalNotification.h`） | B | 与 `powermetrics` 的 pressure level 同一口径：正常、中度、重度、Trapping、Sleeping。从中度起视为降频，温度区标题里中度标橙、重度及以上标红；降频时圆点向外扩散，程度越重越快，系统开了「减弱动态效果」就改成静止光圈。读不到时不显示。只反映因温度而起的限频，低电量模式等主动限速不算在内。 |
| CPU、GPU 温度 | [SensorBridge](../Fanito/Services/SensorBridge.m) 的 IOHID 温度服务和 [SMC 读取器](../Fanito/Services/SMCSensorReader.swift) | C/D | 按 CPU、GPU 分组，对 10–120°C 的有效读数分别求平均（满载时 105°C 以上的读数也要算进去）。CPU 按顺序取第一个有读数的来源：IOHID 的 `pACC/eACC MTR Temp`；按 `machdep.cpu.brand_string` 的芯片代际（M1 到 M6、A18 Pro）选用的那一套 SMC 键；Intel 自己的键；最后是仅 Apple 芯片可用、与代际无关的 IOHID `PMU tdie*` 平均值；满载时它比 CPU 键表的平均值低 10 °C 以上（M3 Max 实测满载 60.7 °C 对 73.3 °C），所以只在本代键表读不到时才用。各代键名含义不同，不会混用。GPU 没有通用保底，只用 IOHID 的 `GPU MTR Temp` 或对应代际的 SMC 键。MTR CPU、tdie、GPU 的发现状态分别记录：只有 MTR CPU 与 GPU 都找到才停止探测；只有 tdie 或缺 GPU 的机型约每 5 分钟重新探测一次，tdie 不会顶替 MTR 的发现状态。每次采样把实际采用的来源（如 `HID MTR`、`SMC M5 table`、`PMU tdie`）和参与平均的传感器随快照保存，诊断报告的「当前读数」里显示。 |
| SSD 温度 | NVMe SMART 的 `TEMPERATURE`；失败时 Apple 芯片取 IOHID `NAND CH*` 平均，Intel 取 SMC `TH0A` 到 `TH9V` 一类的键 | C/D | SMART 只读内置盘（`Protocol Characteristics` 的 `Physical Interconnect Location` 为 `Internal`）；内置盘全部读失败就算失败、走兜底与过期处理，不会改用外置盘驱动风扇曲线，只有完全没有内置 NVMe 时才读外置盘（不缓存）。按开尔文换算，只接受 10–120°C，读成功但温度无效（如 0 K）按失败处理。SMART 和兜底都失败时，历史图可能沿用旧值，调速曲线会排除标为过期的读数。 |
| 风扇转速和范围 | SMC 的 `FNum`、`FxAc`、`FxMn`、`FxMx` | C | 逐台读取实际转速，缓存硬件范围。实际转速必须是有限值且小于 100000，否则跳过该风扇。无风扇或读不到时可能没有读数。SMC 返回「键不存在」的键 60 秒内不再读，之后允许重试（开机和唤醒时偶发的瞬时错误不会让键永久失效）。 |
| 目标转速 | `FxTg` 或 [FanController](../Fanito/Services/FanController.swift) 计算的目标 | C/D | 自动模式读取系统目标，Fanito 接管时优先显示计算目标。实际转速单独显示。 |

[温度曲线](../Fanito/Models/FanControl/FanCurve.swift) 可选 CPU、GPU、二者中较高的有效温度、SSD 或电池。控制点按摄氏度和百分比设置，每台风扇的 0% 到 100% 对应各自的最低到最高转速。预设日常调速有降速滞后和步长限制，实际下发的目标可能与当前温度直接查曲线所得的值不同。

读取数据无需安装控制服务。预设和手动调速由 [后台服务](../FanitoHelper/FanitoHelperService.swift) 写入硬件。预设持续约 30 秒缺少所需温度时，Fanito 会请求交还 macOS。睡眠前服务也会尝试交还，完整唤醒后预设要等新读数才能重新接管。手动模式的定时交还从接管成功后开始，睡眠期间暂停。

## 3. 菜单栏、历史与提醒

- [菜单栏](../Fanito/Views/Components/MenuBarStatusLabel.swift) 每次显示一项。转速可选最快、平均或最慢，功耗取整机负载，温度取 CPU 和 GPU 中较高的有效值。小图表最多显示最近 18 个有效点。
- [温度和风扇历史](../Fanito/Views/Panel/TemperatureSection.swift) 按 5 秒合并一次，同一时段保留每项最近的有效值和各传感器的最高温度。图表可看最近 10 分钟、30 分钟或 1 小时。悬停读数按图上的时间段取平均，峰值取所选范围内的最高记录。风扇柱高按各风扇在自身转速范围内的百分比取平均。
- GPU、网络、磁盘读写和整机功耗的近期记录只在内存保留约 1 分钟。网络和磁盘图各显示最多 30 个样本。
- [提醒](../Fanito/Services/AlertMonitor.swift) 默认关闭。开启后，CPU 占用率、内存使用率、启动卷使用率和 **CPU 温度** 的默认阈值依次为 85%、90%、90% 和 80°C。连续达到或超过阈值至少 30 秒才发通知，慢速指标越线后会复查，重复使用缓存不能单独确认持续超限。修改某项阈值后仅该项重新计时。可选每 5 分钟重复提醒。

## 4. 刷新节奏

下表列出常规目标间隔。传感器读取耗时、手动刷新和窗口切换都会影响实际时间。打开面板或需要实时读数的设置页会加快刷新，单独打开「通用」或「关于」不会提高常规采样频率。温控额外触发的采样会跳过 CPU 负载、内存、网络、磁盘读写、GPU 利用率、降频状态和 CPU 频率。

| 工作 | 常规间隔 | 按需调整 |
| --- | --- | --- |
| CPU、内存、网络和磁盘计数、GPU 利用率、风扇转速、降频状态 | 实时界面可选 0.3、0.5、1、2、5 秒，默认 0.5 秒 | 后台常规采样间隔至少 2 秒。 |
| CPU 实际频率 | 跟随实时界面的采样间隔 | 面板和实时设置页都关着时不读。 |
| 主网卡、磁盘与 GPU 设备列表、启动卷容量 | 实时界面约 5 秒，后台约 60 秒 | 打开界面或强制刷新时可提前更新。 |
| 电源、CPU 和 GPU 温度 | 实时界面约 5 秒，后台约 60 秒 | 运行预设或菜单栏显示温度、功耗时会加快读取。 |
| 预设曲线评估 | 约 2 秒 | 选择 5 秒界面刷新也保留温控节奏。评估时仅在需要改变目标或重新接管时下发。 |
| SSD SMART | 约 5 分钟 | 使用 SSD 温度调速时约 15 秒。 |
| CPU 占用排行（`ps`） | 面板打开时约 2 秒 | 面板关上即停，不在后台读取；下次打开清掉旧排名重新读。在「显示」里关掉「CPU 占用排行」后完全不读。 |

## 5. 本机保存和导出

偏好设置和预设存入 macOS 的 `UserDefaults`。温度与风扇历史约每分钟保存一次，正常退出时有变动会再保存。文件位于 `~/Library/Application Support/com.seaony.Fanito/thermal-history.json`。启动时只载入最近一小时的数据，未运行期间不补采。

面板底部的运行时间取自 `ProcessInfo.systemUptime`。[诊断报告](../Fanito/Services/DiagnosticsReport.swift) 只在用户于关于页导出时生成，保存在用户选择的位置，不包含电脑名称。报告里的家目录换成 `~`，路径里的用户名换成 `<user>`。内容依次是：基本信息（含已挂载卷数）、安装与签名、硬件（型号、芯片、核心布局）、当前读数（含 CPU/GPU 温度、整机功耗和 SSD 温度各自的取值来源）、原始传感器（IOHID 温度服务以及 SMC 的 T、F、P 键）、各来源温度的探测证据（候选键逐个读取结果、会采用哪个来源、电池服务）、风扇控制状态、App 偏好设置、最近 7 天的 Fanito 崩溃报告摘要，以及最近 24 小时 Fanito 与控制服务的日志。命令行导出（`--export-diagnostics`）没有运行中的控制器，风扇控制节改为列出服务注册状态、App 期望的服务构建号和 `launchctl print` 里的 state、pid、runs、last exit code。
