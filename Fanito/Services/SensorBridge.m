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

typedef enum {
    FanitoCPU, FanitoGPU, FanitoTdie, FanitoNAND, FanitoGroupCount
} FanitoHIDGroup;

typedef struct {
    IOHIDEventSystemClientRef client;
    CFArrayRef services;
    IOHIDServiceClientRef *list[FanitoGroupCount];
    CFIndex count[FanitoGroupCount];
} FanitoHIDTemperatureCache;

static void FanitoReleaseHIDTemperatureCache(FanitoHIDTemperatureCache cache) {
    for (int i = 0; i < FanitoGroupCount; i++) free(cache.list[i]);
    if (cache.services) CFRelease(cache.services);
    if (cache.client) CFRelease(cache.client);
}

static FanitoHIDTemperatureCache FanitoCreateHIDTemperatureCache(BOOL storage) {
    FanitoHIDTemperatureCache cache = {0};
    NSDictionary *matching = @{
        @"PrimaryUsagePage": @(0xff00),
        @"PrimaryUsage": @(0x0005),
    };
    cache.client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (cache.client == NULL) return cache;
    IOHIDEventSystemClientSetMatching(cache.client, (__bridge CFDictionaryRef)matching);
    cache.services = IOHIDEventSystemClientCopyServices(cache.client);
    if (cache.services == NULL) return cache;

    CFIndex total = CFArrayGetCount(cache.services);
    for (CFIndex index = 0; index < total; index++) {
        IOHIDServiceClientRef service = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(cache.services, index);
        NSString *name = CFBridgingRelease(IOHIDServiceClientCopyProperty(service, CFSTR("Product")));
        if (![name isKindOfClass:NSString.class]) continue;
        FanitoHIDGroup group;
        if ([name hasPrefix:@"pACC MTR Temp"] || [name hasPrefix:@"eACC MTR Temp"]) group = FanitoCPU;
        else if ([name hasPrefix:@"GPU MTR Temp"]) group = FanitoGPU;
        else if ([name hasPrefix:@"PMU tdie"]) group = FanitoTdie;
        else if ([name hasPrefix:@"NAND CH"]) group = FanitoNAND;
        else continue;
        if ((group == FanitoNAND) != storage) continue;
        if (!cache.list[group]) cache.list[group] = calloc((size_t)total, sizeof(IOHIDServiceClientRef));
        if (cache.list[group]) cache.list[group][cache.count[group]++] = service;
    }
    return cache;
}

NSArray<NSNumber *> *FanitoHIDValidTemperatures(NSInteger count, double (^read)(NSInteger index)) {
    NSMutableArray<NSNumber *> *values = [NSMutableArray array];
    for (NSInteger i = 0; i < count; i++) {
        double value = read(i);
        if (value >= 10 && value <= 120) [values addObject:@(value)];
    }
    return values;
}

typedef struct {
    BOOL seen;
    BOOL armed;
    double delay;
} FanitoHIDRecheck;

typedef struct {
    os_unfair_lock lock;
    FanitoHIDTemperatureCache cache;
    NSTimeInterval nextProbe;
    FanitoHIDRecheck rechecks[FanitoGroupCount];
} FanitoHIDContext;

// NAND 慢读不能持有芯片温度的锁或换掉热路径的服务指针。
static FanitoHIDContext FanitoChipContext = {.lock = OS_UNFAIR_LOCK_INIT};
static FanitoHIDContext FanitoStorageContext = {.lock = OS_UNFAIR_LOCK_INIT};

double FanitoHIDProbeDelay(BOOL hasMTR, BOOL hasTdie, BOOL hasGPU) {
    if (hasMTR && hasGPU) return INFINITY;
    return hasMTR || hasTdie ? 300 : 60;
}

static void FanitoRefreshHIDCacheLocked(FanitoHIDContext *context, BOOL storage, NSTimeInterval now) {
    if (now < context->nextProbe) return;
    FanitoHIDTemperatureCache fresh = FanitoCreateHIDTemperatureCache(storage);
    BOOL found = NO;
    for (int i = 0; i < FanitoGroupCount; i++) {
        FanitoHIDRecheck *recheck = &context->rechecks[i];
        if (recheck->armed) {
            recheck->armed = NO;
            recheck->delay = fmin(recheck->delay * 2, 60);
        }
        if (fresh.count[i]) {
            found = YES;
            recheck->seen = YES;
        }
    }
    if (found) {
        FanitoReleaseHIDTemperatureCache(context->cache);
        context->cache = fresh;
        context->nextProbe = storage ? INFINITY :
            now + FanitoHIDProbeDelay(fresh.count[FanitoCPU] > 0, fresh.count[FanitoTdie] > 0, fresh.count[FanitoGPU] > 0);
    } else {
        context->nextProbe = now + (fresh.services && !context->cache.services ? 60 : 2);
        FanitoReleaseHIDTemperatureCache(fresh);
    }
}

static NSArray<NSNumber *> *FanitoHIDTemperatures(FanitoHIDGroup group) {
    BOOL storage = group == FanitoNAND;
    FanitoHIDContext *context = storage ? &FanitoStorageContext : &FanitoChipContext;
    os_unfair_lock_lock(&context->lock);
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    FanitoRefreshHIDCacheLocked(context, storage, now);
    const int32_t field = FanitoIOHIDEventFieldBase(FanitoIOHIDEventTypeTemperature);
    NSArray<NSNumber *> *values = FanitoHIDValidTemperatures(context->cache.count[group], ^double(NSInteger index) {
        IOHIDServiceClientRef service = context->cache.list[group][index];
        IOHIDEventRef event = IOHIDServiceClientCopyEvent(service, FanitoIOHIDEventTypeTemperature, 0, 0);
        if (!event) return NAN;
        double value = IOHIDEventGetFloatValue(event, field);
        CFRelease(event);
        return value;
    });
    // 各组独立退避，避免 GPU 恢复时抹掉 CPU 的重探测状态。
    FanitoHIDRecheck *recheck = &context->rechecks[group];
    if (values.count) {
        recheck->armed = NO;
        recheck->delay = 2;
    } else if (recheck->seen && !recheck->armed) {
        recheck->delay = fmax(2, recheck->delay);
        context->nextProbe = fmin(context->nextProbe, now + recheck->delay);
        recheck->armed = YES;
    }
    os_unfair_lock_unlock(&context->lock);
    return values;
}

NSArray<NSNumber *> *FanitoHIDCPUTemperatures(void) { return FanitoHIDTemperatures(FanitoCPU); }
NSArray<NSNumber *> *FanitoHIDGPUTemperatures(void) { return FanitoHIDTemperatures(FanitoGPU); }
NSArray<NSNumber *> *FanitoHIDTdieTemperatures(void) { return FanitoHIDTemperatures(FanitoTdie); }
NSArray<NSNumber *> *FanitoHIDNANDTemperatures(void) { return FanitoHIDTemperatures(FanitoNAND); }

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

int32_t FanitoNVMeLocation(id location) {
    if ([location isEqual:@"Internal"]) return 1;
    if ([location isEqual:@"External"]) return 2;
    return 0;
}

static int32_t FanitoNVMeServiceLocation(io_service_t service) {
    CFTypeRef property = IORegistryEntryCreateCFProperty(service, CFSTR("Protocol Characteristics"), kCFAllocatorDefault, 0);
    NSDictionary *characteristics = property == NULL ? nil : CFBridgingRelease(property);
    if (![characteristics isKindOfClass:NSDictionary.class]) return 0;
    return FanitoNVMeLocation(characteristics[@"Physical Interconnect Location"]);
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

BOOL FanitoNVMeSMARTRead(double *outTemperatureCelsius, uint8_t *outCriticalWarning, int32_t *outLocation, uint64_t *outDeviceID) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    // 只缓存内置盘，外置盘每次重新枚举，拔掉或换盘后不会粘住。有内置盘时不会读外置盘。
    static IONVMeSMARTInterface **cachedSmart = NULL;
    static uint64_t cachedDeviceID = 0;

    os_unfair_lock_lock(&lock);
    if (cachedSmart != NULL) {
        if (FanitoReadNVMeSMART(cachedSmart, outTemperatureCelsius, outCriticalWarning)) {
            *outLocation = 1;
            *outDeviceID = cachedDeviceID;
            os_unfair_lock_unlock(&lock);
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
        [FanitoNVMeServiceLocation(candidate) == 1 ? internal : external addObject:@(candidate)];
        candidate = IOIteratorNext(iterator);
    }
    IOObjectRelease(iterator);

    __block IONVMeSMARTInterface **picked = NULL;
    BOOL found = FanitoNVMeSelectSource(internal.count, external.count, ^BOOL(BOOL isInternal, NSUInteger index) {
        io_service_t service = (io_service_t)(isInternal ? internal : external)[index].unsignedIntValue;
        IONVMeSMARTInterface **smart = FanitoCreateNVMeSMARTInterface(service);
        if (smart == NULL) return NO;
        if (!FanitoReadNVMeSMART(smart, outTemperatureCelsius, outCriticalWarning)) {
            (*smart)->Release(smart);
            return NO;
        }
        picked = smart;
        *outLocation = isInternal ? 1 : FanitoNVMeServiceLocation(service);
        if (IORegistryEntryGetRegistryEntryID(service, outDeviceID) != KERN_SUCCESS) *outDeviceID = 0;
        return YES;
    }, NULL, NULL);
    for (NSNumber *entry in [internal arrayByAddingObjectsFromArray:external]) {
        IOObjectRelease((io_service_t)entry.unsignedIntValue);
    }
    if (picked != NULL) {
        if (*outLocation == 1 && *outDeviceID != 0) {
            os_unfair_lock_lock(&lock);
            if (cachedSmart != NULL) {
                (*cachedSmart)->Release(cachedSmart);
            }
            cachedSmart = picked;
            cachedDeviceID = *outDeviceID;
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
