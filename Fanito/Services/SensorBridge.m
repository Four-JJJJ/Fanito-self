#import "SensorBridge.h"

#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/hidsystem/IOHIDEventSystemClient.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#import <libkern/OSThermalNotification.h>
#import <math.h>
#import <notify.h>
#import <os/lock.h>

typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDServiceClient *IOHIDServiceClientRef;

#ifdef __LP64__
typedef double IOHIDFloat;
#else
typedef float IOHIDFloat;
#endif

#define FanitoIOHIDEventFieldBase(type) (type << 16)
#define FanitoIOHIDEventTypeTemperature 15

IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
int IOHIDEventSystemClientSetMatching(IOHIDEventSystemClientRef client, CFDictionaryRef match);
IOHIDEventRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef service, int64_t type, int32_t options, int64_t timestamp);
CFTypeRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef service, CFStringRef property);
IOHIDFloat IOHIDEventGetFloatValue(IOHIDEventRef event, int32_t field);

typedef struct {
    IOHIDEventSystemClientRef client;
    CFArrayRef services;
    IOHIDServiceClientRef *cpuServices;
    CFIndex cpuCount;
    IOHIDServiceClientRef *gpuServices;
    CFIndex gpuCount;
    // 与代际无关的保底：PMU tdie 与 NAND 温度服务
    IOHIDServiceClientRef *tdieServices;
    CFIndex tdieCount;
    IOHIDServiceClientRef *nandServices;
    CFIndex nandCount;
} FanitoHIDTemperatureCache;

static void FanitoReleaseHIDTemperatureCache(FanitoHIDTemperatureCache cache) {
    free(cache.cpuServices);
    free(cache.gpuServices);
    free(cache.tdieServices);
    free(cache.nandServices);
    if (cache.services) CFRelease(cache.services);
    if (cache.client) CFRelease(cache.client);
}

static FanitoHIDTemperatureCache FanitoCreateHIDTemperatureCache(void) {
    FanitoHIDTemperatureCache cache = {0};
    NSDictionary *matching = @{
        @"PrimaryUsagePage": @(0xff00),
        @"PrimaryUsage": @(0x0005),
    };
    cache.client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (cache.client == NULL) {
        return cache;
    }
    IOHIDEventSystemClientSetMatching(cache.client, (__bridge CFDictionaryRef)matching);
    cache.services = IOHIDEventSystemClientCopyServices(cache.client);
    if (cache.services == NULL) return cache;

    CFIndex total = CFArrayGetCount(cache.services);
    IOHIDServiceClientRef *cpuList = total > 0 ? calloc((size_t)total, sizeof(IOHIDServiceClientRef)) : NULL;
    IOHIDServiceClientRef *gpuList = total > 0 ? calloc((size_t)total, sizeof(IOHIDServiceClientRef)) : NULL;
    IOHIDServiceClientRef *tdieList = total > 0 ? calloc((size_t)total, sizeof(IOHIDServiceClientRef)) : NULL;
    IOHIDServiceClientRef *nandList = total > 0 ? calloc((size_t)total, sizeof(IOHIDServiceClientRef)) : NULL;
    CFIndex cpuCount = 0;
    CFIndex gpuCount = 0;
    CFIndex tdieCount = 0;
    CFIndex nandCount = 0;

    for (CFIndex index = 0; index < total; index++) {
        IOHIDServiceClientRef service = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(cache.services, index);
        CFTypeRef property = IOHIDServiceClientCopyProperty(service, CFSTR("Product"));
        NSString *name = property == NULL ? nil : CFBridgingRelease(property);
        if ([name isKindOfClass:NSString.class]) {
            if (([name hasPrefix:@"pACC MTR Temp"] || [name hasPrefix:@"eACC MTR Temp"]) && cpuList != NULL) {
                cpuList[cpuCount++] = service;
            } else if ([name hasPrefix:@"GPU MTR Temp"] && gpuList != NULL) {
                gpuList[gpuCount++] = service;
            } else if ([name hasPrefix:@"PMU tdie"] && tdieList != NULL) {
                tdieList[tdieCount++] = service;
            } else if ([name hasPrefix:@"NAND CH"] && nandList != NULL) {
                nandList[nandCount++] = service;
            }
        }
    }
    cache.cpuServices = cpuList;
    cache.cpuCount = cpuCount;
    cache.gpuServices = gpuList;
    cache.gpuCount = gpuCount;
    cache.tdieServices = tdieList;
    cache.tdieCount = tdieCount;
    cache.nandServices = nandList;
    cache.nandCount = nandCount;
    return cache;
}

static double FanitoAverageHIDTemperature(IOHIDServiceClientRef *services, CFIndex count) {
    if (services == NULL || count <= 0) {
        return NAN;
    }
    double sum = 0;
    CFIndex valid = 0;
    const int32_t field = FanitoIOHIDEventFieldBase(FanitoIOHIDEventTypeTemperature);
    for (CFIndex index = 0; index < count; index++) {
        IOHIDEventRef event = IOHIDServiceClientCopyEvent(services[index], FanitoIOHIDEventTypeTemperature, 0, 0);
        if (event == NULL) {
            continue;
        }
        double value = IOHIDEventGetFloatValue(event, field);
        CFRelease(event);
        if (value >= 10 && value <= 120) {
            sum += value;
            valid++;
        }
    }
    return valid > 0 ? sum / (double)valid : NAN;
}

static os_unfair_lock FanitoHIDLock = OS_UNFAIR_LOCK_INIT;
static FanitoHIDTemperatureCache FanitoHIDCache;
static NSTimeInterval FanitoHIDNextProbe;
// 分别记录 MTR CPU、tdie、GPU 是否出现过：兜底的 tdie 不能顶替 MTR 的发现状态。
static BOOL FanitoHadMTR, FanitoHadTdie, FanitoHadGPU, FanitoHadNAND;

// 「曾经读到过的组现在读不出」触发的快速重查退避：2→4→…→60 秒，该读到的组都读到了就复位到 2 秒。
// 每类读数各记一份，免得 CPU/GPU 读到了把 tdie 或 NAND 的退避冲掉。
typedef struct {
    BOOL armed;
    double delay;
} FanitoHIDRecheck;
static FanitoHIDRecheck FanitoChipRecheck = {NO, 2}, FanitoTdieRecheck = {NO, 2}, FanitoNANDRecheck = {NO, 2};

// 调用时必须持有 FanitoHIDLock。
static void FanitoNoteHIDRecheckLocked(FanitoHIDRecheck *recheck, BOOL missing, NSTimeInterval now) {
    if (!missing) {
        recheck->armed = NO;
        recheck->delay = 2;
    } else if (!recheck->armed) {
        FanitoHIDNextProbe = fmin(FanitoHIDNextProbe, now + recheck->delay);
        recheck->armed = YES;
    }
}

// 快速重查真的执行了：还读不出的话下一轮等更久。
static void FanitoBackOffArmedRechecksLocked(void) {
    FanitoHIDRecheck *all[] = {&FanitoChipRecheck, &FanitoTdieRecheck, &FanitoNANDRecheck};
    for (size_t index = 0; index < sizeof(all) / sizeof(all[0]); index++) {
        if (all[index]->armed) {
            all[index]->armed = NO;
            all[index]->delay = fmin(all[index]->delay * 2, 60);
        }
    }
}

double FanitoHIDProbeDelay(BOOL hasMTR, BOOL hasTdie, BOOL hasGPU) {
    // MTR CPU 与 GPU 都找到才停止探测；缺 MTR 或缺 GPU 的机型是常态（如只有 tdie），低频复查
    if (hasMTR && hasGPU) return INFINITY;
    return hasMTR || hasTdie ? 300 : 60;
}

// 调用时必须持有 FanitoHIDLock。
static void FanitoRefreshHIDCacheLocked(NSTimeInterval now) {
    if (now < FanitoHIDNextProbe) return;
    FanitoBackOffArmedRechecksLocked();
    FanitoHIDTemperatureCache fresh = FanitoCreateHIDTemperatureCache();
    if (fresh.cpuCount || fresh.gpuCount || fresh.tdieCount || fresh.nandCount) {
        FanitoReleaseHIDTemperatureCache(FanitoHIDCache);
        FanitoHIDCache = fresh;
        FanitoHadMTR |= fresh.cpuCount > 0;
        FanitoHadTdie |= fresh.tdieCount > 0;
        FanitoHadGPU |= fresh.gpuCount > 0;
        FanitoHadNAND |= fresh.nandCount > 0;
        FanitoHIDNextProbe = now + FanitoHIDProbeDelay(fresh.cpuCount > 0, fresh.tdieCount > 0, fresh.gpuCount > 0);
    } else {
        // 部分机型只有 SMC 温度键；空匹配低频复查，连接失败则尽快重试。
        FanitoHIDNextProbe = now + (fresh.services && !FanitoHIDCache.services ? 60 : 2);
        FanitoReleaseHIDTemperatureCache(fresh);
    }
}

void FanitoAppleSiliconChipTemperatures(double *outCPUCelsius, double *outGPUCelsius) {
    // 服务指针由 services 数组持有，重建和读取期间不能并发释放。
    os_unfair_lock_lock(&FanitoHIDLock);
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    FanitoRefreshHIDCacheLocked(now);

    double cpu = FanitoAverageHIDTemperature(FanitoHIDCache.cpuServices, FanitoHIDCache.cpuCount);
    double gpu = FanitoAverageHIDTemperature(FanitoHIDCache.gpuServices, FanitoHIDCache.gpuCount);
    // 唤醒后服务可能分批出现，曾经读到过的组消失也要尽快重查（带退避）。
    FanitoNoteHIDRecheckLocked(&FanitoChipRecheck, (FanitoHadMTR && isnan(cpu)) || (FanitoHadGPU && isnan(gpu)), now);
    os_unfair_lock_unlock(&FanitoHIDLock);

    if (outCPUCelsius) *outCPUCelsius = cpu;
    if (outGPUCelsius) *outGPUCelsius = gpu;
}

double FanitoHIDTdieTemperature(void) {
    os_unfair_lock_lock(&FanitoHIDLock);
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    FanitoRefreshHIDCacheLocked(now);
    double value = FanitoAverageHIDTemperature(FanitoHIDCache.tdieServices, FanitoHIDCache.tdieCount);
    FanitoNoteHIDRecheckLocked(&FanitoTdieRecheck, FanitoHadTdie && isnan(value), now);
    os_unfair_lock_unlock(&FanitoHIDLock);
    return value;
}

double FanitoHIDNANDTemperature(void) {
    os_unfair_lock_lock(&FanitoHIDLock);
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    FanitoRefreshHIDCacheLocked(now);
    double value = FanitoAverageHIDTemperature(FanitoHIDCache.nandServices, FanitoHIDCache.nandCount);
    FanitoNoteHIDRecheckLocked(&FanitoNANDRecheck, FanitoHadNAND && isnan(value), now);
    os_unfair_lock_unlock(&FanitoHIDLock);
    return value;
}

NSArray<NSDictionary<NSString *, id> *> *FanitoHIDTemperatureServiceReadings(void) {
    NSMutableArray<NSDictionary<NSString *, id> *> *readings = [NSMutableArray array];
    // 独立的客户端，只读一次，不碰上面的缓存
    IOHIDEventSystemClientRef client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (client == NULL) return readings;
    NSDictionary *matching = @{
        @"PrimaryUsagePage": @(0xff00),
        @"PrimaryUsage": @(0x0005),
    };
    IOHIDEventSystemClientSetMatching(client, (__bridge CFDictionaryRef)matching);
    CFArrayRef services = IOHIDEventSystemClientCopyServices(client);
    const int32_t field = FanitoIOHIDEventFieldBase(FanitoIOHIDEventTypeTemperature);
    for (CFIndex index = 0; services != NULL && index < CFArrayGetCount(services); index++) {
        IOHIDServiceClientRef service = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(services, index);
        CFTypeRef property = IOHIDServiceClientCopyProperty(service, CFSTR("Product"));
        NSString *name = property == NULL ? nil : CFBridgingRelease(property);
        NSMutableDictionary<NSString *, id> *entry = [NSMutableDictionary dictionary];
        entry[@"name"] = [name isKindOfClass:NSString.class] ? name : @"(no Product)";
        CFTypeRef locationProperty = IOHIDServiceClientCopyProperty(service, CFSTR("LocationID"));
        NSNumber *location = locationProperty == NULL ? nil : CFBridgingRelease(locationProperty);
        if ([location isKindOfClass:NSNumber.class]) {
            uint32_t code = location.unsignedIntValue;
            char chars[5] = {(char)(code >> 24), (char)(code >> 16), (char)(code >> 8), (char)code, 0};
            BOOL printable = YES;
            for (int i = 0; i < 4; i++) printable = printable && chars[i] >= 0x20 && chars[i] < 0x7f;
            // 不是可打印四字符码时退回十六进制，免得报告里出现乱码
            entry[@"location"] = printable ? [NSString stringWithUTF8String:chars] : [NSString stringWithFormat:@"0x%08x", code];
        }
        IOHIDEventRef event = IOHIDServiceClientCopyEvent(service, FanitoIOHIDEventTypeTemperature, 0, 0);
        if (event != NULL) {
            entry[@"celsius"] = @(IOHIDEventGetFloatValue(event, field));
            CFRelease(event);
        }
        [readings addObject:entry];
    }
    if (services != NULL) CFRelease(services);
    CFRelease(client);
    return readings;
}

static IONVMeSMARTInterface **FanitoCreateNVMeSMARTInterface(io_service_t service) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    IOReturn pluginResult = IOCreatePlugInInterfaceForService(
        service,
        kIONVMeSMARTUserClientTypeID,
        kIOCFPlugInInterfaceID,
        &plugin,
        &score
    );
    if (pluginResult != kIOReturnSuccess || plugin == NULL) {
        return NULL;
    }
    IONVMeSMARTInterface **smart = NULL;
    HRESULT queryResult = (*plugin)->QueryInterface(
        plugin,
        CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
        (LPVOID *)&smart
    );
    (*plugin)->Release(plugin);
    if (queryResult != S_OK || smart == NULL) {
        return NULL;
    }
    return smart;
}

BOOL FanitoNVMeValidCelsius(uint16_t kelvin, double *outCelsius) {
    double celsius = (double)kelvin - 273.15;
    if (celsius < 10 || celsius > 120) return NO;
    if (outCelsius != NULL) *outCelsius = celsius;
    return YES;
}

static BOOL FanitoNVMeIsInternal(io_service_t service) {
    CFTypeRef property = IORegistryEntryCreateCFProperty(service, CFSTR("Protocol Characteristics"), kCFAllocatorDefault, 0);
    NSDictionary *characteristics = property == NULL ? nil : CFBridgingRelease(property);
    if (![characteristics isKindOfClass:NSDictionary.class]) return NO;
    return [characteristics[@"Physical Interconnect Location"] isEqual:@"Internal"];
}

BOOL FanitoNVMeSelectSource(NSUInteger internalCount, NSUInteger externalCount, BOOL (^read)(BOOL isInternal, NSUInteger index), BOOL *outIsInternal, NSUInteger *outIndex) {
    // 有内置盘就只读内置盘，全部失败即失败；只有完全没有内置盘才退到外置盘。
    BOOL useInternal = internalCount > 0;
    NSUInteger count = useInternal ? internalCount : externalCount;
    for (NSUInteger index = 0; index < count; index++) {
        if (read(useInternal, index)) {
            if (outIsInternal != NULL) *outIsInternal = useInternal;
            if (outIndex != NULL) *outIndex = index;
            return YES;
        }
    }
    return NO;
}

static BOOL FanitoReadNVMeSMART(IONVMeSMARTInterface **smart, double *outTemperatureCelsius, uint8_t *outCriticalWarning) {
    NVMeSMARTData data = {0};
    if ((*smart)->SMARTReadData(smart, &data) != kIOReturnSuccess) return NO;
    // 读成功但温度无效（如 0 K）按失败处理，不能把 0 °C 带进历史和风扇曲线。
    double celsius = 0;
    if (!FanitoNVMeValidCelsius(data.TEMPERATURE, &celsius)) return NO;
    if (outTemperatureCelsius != NULL) *outTemperatureCelsius = celsius;
    if (outCriticalWarning != NULL) *outCriticalWarning = data.CRITICAL_WARNING;
    return YES;
}

BOOL FanitoNVMeSMARTRead(double *outTemperatureCelsius, uint8_t *outCriticalWarning, BOOL *outIsInternal) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    // 只缓存内置盘，外置盘每次重新枚举，拔掉或换盘后不会粘住。有内置盘时不会读外置盘。
    static IONVMeSMARTInterface **cachedSmart = NULL;

    os_unfair_lock_lock(&lock);
    if (cachedSmart != NULL) {
        if (FanitoReadNVMeSMART(cachedSmart, outTemperatureCelsius, outCriticalWarning)) {
            os_unfair_lock_unlock(&lock);
            if (outIsInternal != NULL) *outIsInternal = YES; // 只缓存内置盘
            return YES;
        }
        (*cachedSmart)->Release(cachedSmart);
        cachedSmart = NULL;
    }
    os_unfair_lock_unlock(&lock);

    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IONVMeBlockStorageDevice"), &iterator) != KERN_SUCCESS) {
        return NO;
    }
    NSMutableArray<NSNumber *> *internal = [NSMutableArray array];
    NSMutableArray<NSNumber *> *external = [NSMutableArray array];
    io_service_t candidate = IOIteratorNext(iterator);
    while (candidate != IO_OBJECT_NULL) {
        [FanitoNVMeIsInternal(candidate) ? internal : external addObject:@(candidate)];
        candidate = IOIteratorNext(iterator);
    }
    IOObjectRelease(iterator);

    __block IONVMeSMARTInterface **picked = NULL;
    __block BOOL pickedInternal = NO;
    BOOL found = FanitoNVMeSelectSource(internal.count, external.count, ^BOOL(BOOL isInternal, NSUInteger index) {
        io_service_t service = (io_service_t)(isInternal ? internal : external)[index].unsignedIntValue;
        IONVMeSMARTInterface **smart = FanitoCreateNVMeSMARTInterface(service);
        if (smart == NULL) return NO;
        if (!FanitoReadNVMeSMART(smart, outTemperatureCelsius, outCriticalWarning)) {
            (*smart)->Release(smart);
            return NO;
        }
        picked = smart;
        pickedInternal = isInternal;
        return YES;
    }, NULL, NULL);
    for (NSNumber *entry in [internal arrayByAddingObjectsFromArray:external]) {
        IOObjectRelease((io_service_t)entry.unsignedIntValue);
    }
    if (found && outIsInternal != NULL) *outIsInternal = pickedInternal;
    if (picked != NULL) {
        if (pickedInternal) {
            os_unfair_lock_lock(&lock);
            if (cachedSmart != NULL) {
                (*cachedSmart)->Release(cachedSmart);
            }
            cachedSmart = picked;
            os_unfair_lock_unlock(&lock);
        } else {
            (*picked)->Release(picked);
        }
    }
    return found;
}

int FanitoThermalPressureLevel(void) {
    static int token = NOTIFY_TOKEN_INVALID;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    // 只留注册成功的 token，失败了下次采样再注册
    if (token == NOTIFY_TOKEN_INVALID && notify_register_check(kOSThermalNotificationPressureLevelName, &token) != NOTIFY_STATUS_OK) {
        token = NOTIFY_TOKEN_INVALID;
    }
    uint64_t level = 0;
    BOOL ok = token != NOTIFY_TOKEN_INVALID && notify_get_state(token, &level) == NOTIFY_STATUS_OK;
    os_unfair_lock_unlock(&lock);
    return ok ? (int)level : -1;
}
