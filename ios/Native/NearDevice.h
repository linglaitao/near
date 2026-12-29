#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __OBJC__
#import "../Near/NearLocalServices.h"
#import "../Near/NearWhisper.h"
#endif

typedef struct NearDeviceHandle NearDeviceHandle;
typedef struct { int32_t status; uint8_t *bytes; size_t count; } NearDeviceReply;

NearDeviceHandle *near_device_new(void);
// 1 prepare (IPv4 loopback only), 2 accept (same device only), 3 verify (port + record), 4 open,
// 5 display, 6 PNG, 7 tap (normalized upright coordinates),
// 8 swipe (start x,y + JSON {end_x,end_y,duration_ms}), 9 hold (port = ms),
// 10 start local video + HID (UTF-8 OS version), returns one capability status byte.
// 11 prepare Bonjour host (no input address, same-device peers and PIN required).
// 12 mount verified Cryptex assets (absolute path, explicit owner request), then verify again.
// 13 read AX orientation (0 if unavailable), no labels, text or actions.
NearDeviceReply near_device_request(const NearDeviceHandle *, uint8_t operation,
    uint16_t port, const uint8_t *bytes, size_t count, double x, double y);
void near_reply_free(NearDeviceReply);
uint32_t near_pair_code(const NearDeviceHandle *);
uint8_t near_pair_connected(const NearDeviceHandle *);
void near_device_stop(const NearDeviceHandle *);
void near_device_free(NearDeviceHandle *);
