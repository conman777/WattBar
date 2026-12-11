#ifndef WATTBAR_SENSORS_H
#define WATTBAR_SENSORS_H

// Imported into Swift with -import-objc-header. Readings return a negative
// value when unavailable.
double wattbar_gpu_watts(void);
void wattbar_gpu_reset(void);
double wattbar_cpu_temperature_celsius(void);
double wattbar_fan_rpm(void);

#endif
