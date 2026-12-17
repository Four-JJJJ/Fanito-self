#ifndef FANITO_APPLE_SMC_H
#define FANITO_APPLE_SMC_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

// 这一层 C 把 AppleSMC 的私有结构体挡在 Swift 之外。
typedef struct {
    uint32_t data_type;
    uint32_t data_size;
    uint8_t bytes[32];
} FanitoSMCValue;

bool fanito_smc_valid_reply(size_t reply_size);
bool fanito_smc_valid_size(uint32_t data_size);
int fanito_smc_open(void);
void fanito_smc_close(void);
// 重建被 AppleSMC 断开的连接（服务重启、端口失效），保留原有使用者数；
// 没人打开时返回 kIOReturnNotOpen。重建期间其他线程的调用可能用到已关闭的端口，
// 所以进程内所有 SMC 调用必须在同一个线程（队列）里串行进行。
int fanito_smc_reopen(void);
int fanito_smc_read(uint32_t key, FanitoSMCValue *value);
int fanito_smc_write(uint32_t key, const FanitoSMCValue *value);

#endif
