#include "AppleSMC.h"
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdbool.h>
#include <string.h>

// AppleSMC 外部方法的 ABI。苹果没有公开支持风扇目标转速控制的接口，
// 所以单独隔离在这里。
typedef struct {
    uint8_t major;
    uint8_t minor;
    uint8_t build;
    uint8_t reserved;
    uint16_t release;
} SMCVersion;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpu_plimit;
    uint32_t gpu_plimit;
    uint32_t mem_plimit;
} SMCPLimitData;

typedef struct {
    uint32_t data_size;
    uint32_t data_type;
    uint8_t data_attributes;
} SMCKeyInfoData;

typedef struct {
    uint32_t key;
    SMCVersion version;
    uint16_t plimit_data_size;
    SMCPLimitData plimit_data;
    SMCKeyInfoData key_info;
    uint8_t result;
    uint8_t status;
    uint8_t data8;
    uint32_t data32;
    uint8_t bytes[32];
} SMCParamStruct;

enum { kSMCGetKeyInfo = 9, kSMCReadBytes = 5, kSMCWriteBytes = 6, kSMCMethod = 2 };
static io_connect_t connection = IO_OBJECT_NULL;
// 连接是进程级的，每个使用者记一次引用。
static pthread_mutex_t connection_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned int connection_users = 0;

bool fanito_smc_valid_reply(size_t reply_size) {
    return reply_size == sizeof(SMCParamStruct);
}

bool fanito_smc_valid_size(uint32_t data_size) {
    return data_size > 0 && data_size <= sizeof(((FanitoSMCValue *)0)->bytes);
}

static kern_return_t smc_call(SMCParamStruct *input, SMCParamStruct *output) {
    size_t output_size = sizeof(*output);
    kern_return_t result = IOConnectCallStructMethod(connection, kSMCMethod, input, sizeof(*input), output, &output_size);
    if (result == KERN_SUCCESS && !fanito_smc_valid_reply(output_size)) return kIOReturnUnderrun;
    return result;
}

// 调用方持有 connection_lock。
static kern_return_t smc_connect(void) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (service == IO_OBJECT_NULL) return KERN_FAILURE;
    kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    if (result != KERN_SUCCESS) connection = IO_OBJECT_NULL;
    return result;
}

int fanito_smc_open(void) {
    pthread_mutex_lock(&connection_lock);
    kern_return_t result = KERN_SUCCESS;
    if (connection == IO_OBJECT_NULL) result = smc_connect();
    if (result == KERN_SUCCESS) connection_users += 1;
    pthread_mutex_unlock(&connection_lock);
    return result;
}

int fanito_smc_reopen(void) {
    pthread_mutex_lock(&connection_lock);
    kern_return_t result = kIOReturnNotOpen;
    if (connection_users > 0) {
        if (connection != IO_OBJECT_NULL) IOServiceClose(connection);
        connection = IO_OBJECT_NULL;
        result = smc_connect();
    }
    pthread_mutex_unlock(&connection_lock);
    return result;
}

void fanito_smc_close(void) {
    pthread_mutex_lock(&connection_lock);
    if (connection_users > 0) connection_users -= 1;
    if (connection_users == 0 && connection != IO_OBJECT_NULL) {
        IOServiceClose(connection);
        connection = IO_OBJECT_NULL;
    }
    pthread_mutex_unlock(&connection_lock);
}

int fanito_smc_read(uint32_t key, FanitoSMCValue *value) {
    if (connection == IO_OBJECT_NULL) return kIOReturnNotOpen;
    if (value == NULL) return KERN_INVALID_ARGUMENT;
    SMCParamStruct input = {0}, output = {0};
    input.key = key;
    input.data8 = kSMCGetKeyInfo;
    kern_return_t result = smc_call(&input, &output);
    if (result != KERN_SUCCESS) return result;
    if (output.result != 0) return 0x10000 | output.result;
    if (!fanito_smc_valid_size(output.key_info.data_size)) return kIOReturnBadArgument;

    input.key_info = output.key_info;
    input.data8 = kSMCReadBytes;
    memset(&output, 0, sizeof(output));
    result = smc_call(&input, &output);
    if (result != KERN_SUCCESS) return result;
    if (output.result != 0) return 0x10000 | output.result;
    value->data_type = input.key_info.data_type;
    value->data_size = input.key_info.data_size;
    memset(value->bytes, 0, sizeof(value->bytes));
    memcpy(value->bytes, output.bytes, value->data_size);
    return KERN_SUCCESS;
}

int fanito_smc_write(uint32_t key, const FanitoSMCValue *value) {
    if (connection == IO_OBJECT_NULL) return kIOReturnNotOpen;
    if (value == NULL || !fanito_smc_valid_size(value->data_size)) return KERN_INVALID_ARGUMENT;
    SMCParamStruct input = {0}, output = {0};
    input.key = key;
    input.key_info.data_type = value->data_type;
    input.key_info.data_size = value->data_size;
    input.data8 = kSMCWriteBytes;
    memcpy(input.bytes, value->bytes, value->data_size);
    kern_return_t result = smc_call(&input, &output);
    if (result != KERN_SUCCESS) return result;
    if (output.result != 0) return 0x10000 | output.result;
    return KERN_SUCCESS;
}
