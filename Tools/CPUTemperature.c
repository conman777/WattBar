#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <math.h>
#include <stdint.h>
#ifdef WATTBAR_CPU_TEMPERATURE_TEST
#include <stdio.h>
#endif
#include <string.h>

#include "WattBarSensors.h"

// Apple's SMC interface is private, just like the IOReport interface used by
// WattBar's GPU reader. Failures are reported as unavailable to the Swift UI.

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
    uint32_t cpu_limit;
    uint32_t gpu_limit;
    uint32_t memory_limit;
} SMCPowerLimit;

typedef struct {
    uint32_t data_size;
    uint32_t data_type;
    uint8_t data_attributes;
} SMCKeyInfo;

typedef struct {
    uint32_t key;
    SMCVersion version;
    SMCPowerLimit power_limit;
    SMCKeyInfo key_info;
    uint8_t result;
    uint8_t status;
    uint8_t command;
    uint32_t data32;
    uint8_t bytes[32];
} SMCKeyData;

#define CPU_KEY_CAPACITY 256
#define CPU_SAMPLE_LIMIT 4
// SMC result code for a key this Mac does not have.
#define SMC_KEY_NOT_FOUND 132

static io_connect_t connection;
static uint32_t cpu_keys[CPU_SAMPLE_LIMIT];
static size_t cpu_key_count;
static int keys_discovered;
// 0 = unchecked, 1 = preferred_key valid, -1 = all preferred keys definitely missing
static int preferred_state;
static uint32_t preferred_key;

// Sensor metadata is stable; temperature values are still fetched on every read.
// Keys the SMC reports as missing are cached with data_size 0 so the preferred
// keys absent on most Macs cost one lookup per launch, not one per refresh.
// Room for every discovered CPU key plus the preferred keys, #KEY and fan keys.
static struct { uint32_t key; SMCKeyInfo info; } key_info_cache[CPU_KEY_CAPACITY + 16];
static size_t key_info_count;

static void forget_key_info(uint32_t key) {
    for (size_t index = 0; index < key_info_count; index++) {
        if (key_info_cache[index].key == key) {
            key_info_cache[index] = key_info_cache[--key_info_count];
            return;
        }
    }
}

static uint32_t fourcc(const char name[4]) {
    return ((uint32_t)(uint8_t)name[0] << 24)
        | ((uint32_t)(uint8_t)name[1] << 16)
        | ((uint32_t)(uint8_t)name[2] << 8)
        | (uint32_t)(uint8_t)name[3];
}

static int smc_call(const SMCKeyData *input, SMCKeyData *output) {
    size_t output_size = sizeof(*output);
    memset(output, 0, sizeof(*output));
    kern_return_t status = IOConnectCallStructMethod(
        connection,
        2,
        input,
        sizeof(*input),
        output,
        &output_size
    );
    return status == KERN_SUCCESS && output->result == 0;
}

static int setup_smc(void) {
    if (connection != IO_OBJECT_NULL) return 1;

    CFMutableDictionaryRef matching = IOServiceMatching("AppleSMCKeysEndpoint");
    if (!matching) return 0;

    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS) {
        return 0;
    }

    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        io_connect_t candidate = IO_OBJECT_NULL;
        if (IOServiceOpen(service, mach_task_self(), 0, &candidate) == KERN_SUCCESS) {
            connection = candidate;
        }
        IOObjectRelease(service);
        if (connection != IO_OBJECT_NULL) break;
    }
    IOObjectRelease(iterator);
    return connection != IO_OBJECT_NULL;
}

static void cache_key_info(uint32_t key, SMCKeyInfo info) {
    if (key_info_count < sizeof(key_info_cache) / sizeof(key_info_cache[0])) {
        key_info_cache[key_info_count].key = key;
        key_info_cache[key_info_count++].info = info;
    }
}

static int read_key_info(uint32_t key, SMCKeyInfo *info) {
    for (size_t index = 0; index < key_info_count; index++) {
        if (key_info_cache[index].key == key) {
            *info = key_info_cache[index].info;
            return info->data_size != 0;
        }
    }
    SMCKeyData input = {0};
    SMCKeyData output;
    input.key = key;
    input.command = 9;
    if (!smc_call(&input, &output)) {
        // Only a definite "no such key" is cached; transport errors are retried.
        if (output.result == SMC_KEY_NOT_FOUND) cache_key_info(key, (SMCKeyInfo){0});
        return 0;
    }
    *info = output.key_info;
    if (info->data_size == 0 || info->data_size > 32) {
        cache_key_info(key, (SMCKeyInfo){0});
        return 0;
    }
    cache_key_info(key, *info);
    return 1;
}

static int read_key(uint32_t key, SMCKeyInfo *info, uint8_t bytes[32]) {
    if (!read_key_info(key, info) || info->data_size == 0 || info->data_size > 32) return 0;

    SMCKeyData input = {0};
    SMCKeyData output;
    input.key = key;
    input.key_info = *info;
    input.command = 5;
    if (!smc_call(&input, &output)) {
        forget_key_info(key);
        return 0;
    }
    memcpy(bytes, output.bytes, info->data_size);
    return 1;
}

static int decode_temperature(uint32_t key, double *temperature) {
    SMCKeyInfo info;
    uint8_t bytes[32];
    if (!read_key(key, &info, bytes)) return 0;

    double value;
    if (info.data_type == fourcc("flt ") && info.data_size == 4) {
        float raw;
        memcpy(&raw, bytes, sizeof(raw));
        value = raw;
    } else if (info.data_type == fourcc("sp78") && info.data_size >= 2) {
        int16_t raw = (int16_t)(((uint16_t)bytes[0] << 8) | bytes[1]);
        value = (double)raw / 256.0;
    } else {
        return 0;
    }

    if (!isfinite(value) || value <= 0 || value > 150) return 0;
    *temperature = value;
    return 1;
}

static int key_is_cached_missing(uint32_t key) {
    for (size_t index = 0; index < key_info_count; index++) {
        if (key_info_cache[index].key == key) return key_info_cache[index].info.data_size == 0;
    }
    return 0;
}

static void append_strided_keys(const uint32_t *source, size_t source_count, size_t max_to_add) {
    if (source_count == 0 || max_to_add == 0 || cpu_key_count >= CPU_SAMPLE_LIMIT) return;
    size_t remaining = CPU_SAMPLE_LIMIT - cpu_key_count;
    size_t want = max_to_add < remaining ? max_to_add : remaining;
    if (source_count <= want) {
        for (size_t i = 0; i < source_count; i++) {
            cpu_keys[cpu_key_count++] = source[i];
        }
        return;
    }
    for (size_t i = 0; i < want; i++) {
        size_t pos = want == 1 ? source_count / 2 : (i * (source_count - 1)) / (want - 1);
        cpu_keys[cpu_key_count++] = source[pos];
    }
}

static void discover_cpu_keys(void) {
    if (keys_discovered) return;
    keys_discovered = 1;

    SMCKeyInfo count_info;
    uint8_t count_bytes[32];
    if (!read_key(fourcc("#KEY"), &count_info, count_bytes) || count_info.data_size < 4) return;

    uint32_t count = ((uint32_t)count_bytes[0] << 24)
        | ((uint32_t)count_bytes[1] << 16)
        | ((uint32_t)count_bytes[2] << 8)
        | count_bytes[3];

    uint32_t p_keys[CPU_KEY_CAPACITY];
    uint32_t e_keys[CPU_KEY_CAPACITY];
    uint32_t s_keys[CPU_KEY_CAPACITY];
    size_t p_count = 0, e_count = 0, s_count = 0;

    for (uint32_t index = 0; index < count; index++) {
        SMCKeyData input = {0};
        SMCKeyData output;
        input.command = 8;
        input.data32 = index;
        if (!smc_call(&input, &output)) continue;
        char first = (char)(output.key >> 24);
        if (first != 'T') continue;
        char second = (char)(output.key >> 16);
        if (second == 'p' && p_count < CPU_KEY_CAPACITY) {
            p_keys[p_count++] = output.key;
        } else if (second == 'e' && e_count < CPU_KEY_CAPACITY) {
            e_keys[e_count++] = output.key;
        } else if (second == 's' && s_count < CPU_KEY_CAPACITY) {
            s_keys[s_count++] = output.key;
        }
    }

    // Filter candidates down to valid readable temperature sensors once at discovery time,
    // preferring actual CPU die clusters (Tp*/Te*) over chassis/system sensors (Ts*).
    size_t valid_e = 0, valid_p = 0;
    for (size_t i = 0; i < e_count; i++) {
        double value;
        if (decode_temperature(e_keys[i], &value)) e_keys[valid_e++] = e_keys[i];
    }
    for (size_t i = 0; i < p_count; i++) {
        double value;
        if (decode_temperature(p_keys[i], &value)) p_keys[valid_p++] = p_keys[i];
    }

    // Sample up to CPU_SAMPLE_LIMIT (4) evenly strided sensors covering both E and P clusters.
    // On Apple silicon this tracks the full cluster mean within ~0.1-0.2 C while cutting
    // SMC mailbox IPCs by ~85% (e.g., 28 -> 4 calls per refresh).
    if (valid_e > 0 && valid_p > 0) {
        size_t want_e = valid_p >= 3 ? 1 : (CPU_SAMPLE_LIMIT > valid_p ? CPU_SAMPLE_LIMIT - valid_p : 1);
        if (want_e > valid_e) want_e = valid_e;
        append_strided_keys(e_keys, valid_e, want_e);
        append_strided_keys(p_keys, valid_p, CPU_SAMPLE_LIMIT - cpu_key_count);
    } else if (valid_p > 0) {
        append_strided_keys(p_keys, valid_p, CPU_SAMPLE_LIMIT);
    } else if (valid_e > 0) {
        append_strided_keys(e_keys, valid_e, CPU_SAMPLE_LIMIT);
    } else {
        size_t valid_s = 0;
        for (size_t i = 0; i < s_count; i++) {
            double value;
            if (decode_temperature(s_keys[i], &value)) s_keys[valid_s++] = s_keys[i];
        }
        append_strided_keys(s_keys, valid_s, CPU_SAMPLE_LIMIT);
    }
}

double wattbar_cpu_temperature_celsius(void) {
    if (!setup_smc()) return -1.0;

    if (preferred_state == 1) {
        double value;
        if (decode_temperature(preferred_key, &value)) return value;
    } else if (preferred_state == 0) {
        // Prefer dedicated CPU die/package readings when the current Mac exposes one.
        const char *preferred[] = {"TCMz", "TC0P", "TC0D", "TC0E"};
        int all_missing = 1;
        for (size_t index = 0; index < sizeof(preferred) / sizeof(preferred[0]); index++) {
            uint32_t key = fourcc(preferred[index]);
            double value;
            if (decode_temperature(key, &value)) {
                preferred_key = key;
                preferred_state = 1;
                return value;
            }
            if (!key_is_cached_missing(key)) all_missing = 0;
        }
        if (all_missing) preferred_state = -1;
    }

    // Apple changes individual sensor keys between SoC generations. Average a
    // strided subset of CPU die sensors as a portable, low-IPC fallback.
    discover_cpu_keys();
    double total = 0;
    size_t valid_count = 0;
    for (size_t index = 0; index < cpu_key_count; index++) {
        double value;
        if (decode_temperature(cpu_keys[index], &value)) {
            total += value;
            valid_count++;
        }
    }

    return valid_count > 0 ? total / (double)valid_count : -1.0;
}

#define FAN_CAPACITY 4
// -1 means unqueried; 0 means fanless or unavailable.
static int cached_fan_count = -1;

static int decode_fan_speed(uint32_t key, double *rpm) {
    SMCKeyInfo info;
    uint8_t bytes[32];
    if (!read_key(key, &info, bytes) || info.data_type != fourcc("flt ") || info.data_size != 4) return 0;

    float raw;
    memcpy(&raw, bytes, sizeof(raw));
    if (!isfinite(raw) || raw < 0 || raw > 20000) return 0;
    *rpm = raw;
    return 1;
}

double wattbar_fan_rpm(void) {
    if (cached_fan_count < 0) {
        if (!setup_smc()) return -1.0;
        uint32_t key = fourcc("FNum");
        SMCKeyInfo count_info;
        uint8_t count_bytes[32];
        if (read_key(key, &count_info, count_bytes) && count_info.data_size >= 1) {
            cached_fan_count = count_bytes[0] < FAN_CAPACITY ? count_bytes[0] : FAN_CAPACITY;
        } else {
            if (key_is_cached_missing(key)) cached_fan_count = 0;
            return -1.0;
        }
    }
    if (cached_fan_count == 0) return -1.0;

    // Report the fastest fan; on two-fan Macs it is the one you hear.
    double fastest = -1.0;
    for (int index = 0; index < cached_fan_count; index++) {
        const char name[4] = {'F', (char)('0' + index), 'A', 'c'};
        double rpm;
        if (decode_fan_speed(fourcc(name), &rpm) && rpm > fastest) fastest = rpm;
    }
    return fastest;
}

#ifdef WATTBAR_CPU_TEMPERATURE_TEST
int main(void) {
    double temperature = wattbar_cpu_temperature_celsius();
    if (temperature < 0) {
        fprintf(stderr, "CPU temperature unavailable\n");
        return 1;
    }
    printf("%.1f °C\n", temperature);
    return 0;
}
#endif
