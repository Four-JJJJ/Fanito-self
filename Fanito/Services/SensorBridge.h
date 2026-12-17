#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 直接计算 Apple Silicon 的 CPU、GPU 平均温度（有效范围 10–120 °C，没读到写入 NAN）
FOUNDATION_EXPORT void FanitoAppleSiliconChipTemperatures(double *outCPUCelsius, double *outGPUCelsius);
/// 与代际无关的 PMU tdie 平均温度（10–120 °C），没读到返回 NAN；只在 CPU 键表也读不到时才需要调用
FOUNDATION_EXPORT double FanitoHIDTdieTemperature(void);
/// HID 枚举后到下次重新探测的间隔（秒）：MTR CPU 与 GPU 都找到才返回无穷；只有 MTR 或 tdie 返回 300；都没有返回 60
FOUNDATION_EXPORT double FanitoHIDProbeDelay(BOOL hasMTR, BOOL hasTdie, BOOL hasGPU);
/// Apple 芯片内置闪存的 HID `NAND CH*` 温度平均（10–120 °C），没读到返回 NAN
FOUNDATION_EXPORT double FanitoHIDNANDTemperature(void);
/// 诊断导出用：列出全部 HID 温度服务，每项含 name（Product）、location（LocationID 的四字符码）和 celsius；读不到的键不放
FOUNDATION_EXPORT NSArray<NSDictionary<NSString *, id> *> *FanitoHIDTemperatureServiceReadings(void);
/// SMART 温度（开尔文）换算成摄氏度；只接受 10–120 °C，否则返回 NO
FOUNDATION_EXPORT BOOL FanitoNVMeValidCelsius(uint16_t kelvin, double *outCelsius);
/// 选盘决策：存在内置盘时只依次尝试内置盘（全部失败就失败，不退到外置盘）；没有内置盘才依次尝试外置盘。read 返回 YES 即采用
FOUNDATION_EXPORT BOOL FanitoNVMeSelectSource(NSUInteger internalCount, NSUInteger externalCount, BOOL (^NS_NOESCAPE read)(BOOL isInternal, NSUInteger index), BOOL *_Nullable outIsInternal, NSUInteger *_Nullable outIndex);
/// 读取 NVMe SMART 温度（10–120 °C）与 CRITICAL_WARNING；有内置盘只读内置盘，没有内置盘才读外置盘。成功返回 YES，失败返回 NO；outIsInternal 返回读到的是不是内置盘
FOUNDATION_EXPORT BOOL FanitoNVMeSMARTRead(double *outTemperatureCelsius, uint8_t *outCriticalWarning, BOOL *_Nullable outIsInternal);
/// 系统热压力等级（0 正常、1 中度、2 重度、3 Trapping、4 Sleeping，同 powermetrics），读不到返回 -1
FOUNDATION_EXPORT int FanitoThermalPressureLevel(void);

NS_ASSUME_NONNULL_END
