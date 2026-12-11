#include <IOKit/IOKitLib.h>
#include <assert.h>
#include <stdio.h>

static kern_return_t mock_smc_call(io_connect_t connection, uint32_t selector,
    const void *input, size_t input_size, void *output, size_t *output_size);
#define IOConnectCallStructMethod mock_smc_call
#include "../Tools/CPUTemperature.c"
#undef IOConnectCallStructMethod

static int metadata_calls;
static int value_calls;
static int fail_value;
static int fail_metadata;
static int fan_count_metadata_calls;
static int fan_count_value_calls;
static int fan_count_missing;
static float sensor_value = 45;
static uint8_t fan_count;
static float fan_rpm = 2500;
static kern_return_t mock_smc_call(io_connect_t connection, uint32_t selector,
    const void *raw_input, size_t input_size, void *raw_output, size_t *output_size) {
    const SMCKeyData *input = raw_input;
    SMCKeyData *output = raw_output;
    int is_fan_count = input->key == fourcc("FNum");
    if (input->command == 9) {
        metadata_calls++;
        if (is_fan_count) fan_count_metadata_calls++;
        if (fail_metadata) return kIOReturnError;
        if (input->key == fourcc("TC0P") || (is_fan_count && fan_count_missing)) {
            output->result = SMC_KEY_NOT_FOUND;
            return KERN_SUCCESS;
        }
        output->key_info.data_size = is_fan_count ? 1 : 4;
        output->key_info.data_type = is_fan_count ? fourcc("ui8 ") : fourcc("flt ");
    } else if (input->command == 5) {
        value_calls++;
        if (fail_value) return kIOReturnError;
        if (is_fan_count) {
            fan_count_value_calls++;
            output->bytes[0] = fan_count;
        } else {
            const float *value = (char)(input->key >> 24) == 'F' ? &fan_rpm : &sensor_value;
            memcpy(output->bytes, value, sizeof(*value));
        }
    }
    return KERN_SUCCESS;
}
int main(void) {
    double temperature;
    uint32_t key = fourcc("Tp01");
    assert(decode_temperature(key, &temperature) && temperature == 45);
    sensor_value = 55;
    assert(decode_temperature(key, &temperature) && temperature == 55);
    assert(metadata_calls == 1 && value_calls == 2);
    fail_value = 1;
    assert(!decode_temperature(key, &temperature));
    fail_value = 0;
    assert(decode_temperature(key, &temperature) && temperature == 55);
    assert(metadata_calls == 2 && value_calls == 4);

    uint32_t missing = fourcc("TC0P");
    assert(!decode_temperature(missing, &temperature));
    assert(!decode_temperature(missing, &temperature));
    assert(metadata_calls == 3 && value_calls == 4);

    uint32_t flaky = fourcc("Tp02");
    fail_metadata = 1;
    assert(!decode_temperature(flaky, &temperature));
    fail_metadata = 0;
    assert(decode_temperature(flaky, &temperature) && temperature == 55);
    assert(metadata_calls == 5);
    puts("Passed CPU metadata cache freshness, recovery and missing-key checks");

    connection = 1;
    assert(wattbar_fan_rpm() < 0);
    fan_count = 1;
    assert(wattbar_fan_rpm() < 0);
    assert(fan_count_metadata_calls == 1 && fan_count_value_calls == 1);

    // Simulate a new launch on a Mac with a fan.
    cached_fan_count = -1;
    forget_key_info(fourcc("FNum"));
    assert(wattbar_fan_rpm() == 2500);
    fan_count = 0;
    fan_rpm = 0;
    assert(wattbar_fan_rpm() == 0);
    fan_rpm = -5;
    assert(wattbar_fan_rpm() < 0);
    assert(fan_count_metadata_calls == 2 && fan_count_value_calls == 2);

    // A missing FNum is also cached as unavailable.
    cached_fan_count = -1;
    forget_key_info(fourcc("FNum"));
    fan_count_missing = 1;
    assert(wattbar_fan_rpm() < 0);
    assert(wattbar_fan_rpm() < 0);
    assert(fan_count_metadata_calls == 3 && fan_count_value_calls == 2);

    // Transient SMC errors must not permanently disable fan reporting.
    cached_fan_count = -1;
    forget_key_info(fourcc("FNum"));
    fan_count_missing = 0;
    fan_count = 1;
    fan_rpm = 1800;
    fail_metadata = 1;
    assert(wattbar_fan_rpm() < 0);
    fail_metadata = 0;
    fail_value = 1;
    assert(wattbar_fan_rpm() < 0);
    fail_value = 0;
    assert(wattbar_fan_rpm() == 1800);
    assert(cached_fan_count == 1);
    puts("Passed fan count caching, recovery, speed, stopped-fan and invalid-reading checks");

    // Verify strided selection caps discovered CPU sensors to CPU_SAMPLE_LIMIT (4).
    cpu_key_count = 0;
    uint32_t sample_e[4] = { fourcc("Te01"), fourcc("Te02"), fourcc("Te03"), fourcc("Te04") };
    uint32_t sample_p[10] = {
        fourcc("Tp01"), fourcc("Tp02"), fourcc("Tp03"), fourcc("Tp04"), fourcc("Tp05"),
        fourcc("Tp06"), fourcc("Tp07"), fourcc("Tp08"), fourcc("Tp09"), fourcc("Tp10")
    };
    append_strided_keys(sample_e, 4, 1);
    append_strided_keys(sample_p, 10, CPU_SAMPLE_LIMIT - cpu_key_count);
    assert(cpu_key_count == CPU_SAMPLE_LIMIT);
    assert(cpu_keys[0] == fourcc("Te03"));
    assert(cpu_keys[1] == fourcc("Tp01"));
    assert(cpu_keys[3] == fourcc("Tp10"));
    puts("Passed strided CPU sensor selection checks");
}
