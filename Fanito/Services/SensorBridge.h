#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 保留每个有效温度，均值和热点由同一批样本计算。
FOUNDATION_EXPORT NSArray<NSNumber *> *FanitoHIDValidTemperatures(NSInteger count, double (^NS_NOESCAPE read)(NSInteger index));
FOUNDATION_EXPORT NSArray<NSNumber *> *FanitoHIDCPUTemperatures(void);
FOUNDATION_EXPORT NSArray<NSNumber *> *FanitoHIDGPUTemperatures(void);
FOUNDATION_EXPORT NSArray<NSNumber *> *FanitoHIDTdieTemperatures(void);
FOUNDATION_EXPORT NSArray<NSNumber *> *FanitoHIDNANDTemperatures(void);
/// HID 枚举后到下次重新探测的间隔（秒）：MTR CPU 与 GPU 都找到才返回无穷；只有 MTR 或 tdie 返回 300；都没有返回 60
FOUNDATION_EXPORT double FanitoHIDProbeDelay(BOOL hasMTR, BOOL hasTdie, BOOL hasGPU);
/// 诊断导出用：列出全部 HID 温度服务，每项含 name（Product）、location（LocationID 的四字符码）和 celsius；读不到的键不放
FOUNDATION_EXPORT NSArray<NSDictionary<NSString *, id> *> *FanitoHIDTemperatureServiceReadings(void);
/// SMART 温度（开尔文）换算成摄氏度；只接受 10–120 °C，否则返回 NO
FOUNDATION_EXPORT BOOL FanitoNVMeValidCelsius(uint16_t kelvin, double *outCelsius);
/// 选盘决策：存在内置盘时只依次尝试内置盘（全部失败就失败，不退到外置盘）；没有内置盘才依次尝试外置盘。read 返回 YES 即采用
FOUNDATION_EXPORT BOOL FanitoNVMeSelectSource(NSUInteger internalCount, NSUInteger externalCount, BOOL (^NS_NOESCAPE read)(BOOL isInternal, NSUInteger index), BOOL *_Nullable outIsInternal, NSUInteger *_Nullable outIndex);
/// 内置 1，外置 2，未知 0。设备身份只在本次开机有效，0 表示未知。
FOUNDATION_EXPORT int32_t FanitoNVMeLocation(id _Nullable location);
FOUNDATION_EXPORT BOOL FanitoNVMeSMARTRead(double *outTemperatureCelsius, uint8_t *outCriticalWarning, int32_t *outLocation, uint64_t *outDeviceID);
/// 系统热压力等级（0 正常、1 中度、2 重度、3 Trapping、4 Sleeping，同 powermetrics），读不到返回 -1
FOUNDATION_EXPORT int FanitoThermalPressureLevel(void);

NS_ASSUME_NONNULL_END
