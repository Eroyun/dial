#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

// Private IOKit API used on Apple silicon to talk I2C (DDC/CI) to external displays.
// Same entry points used by MonitorControl, m1ddc and BetterDisplay.
typedef CFTypeRef IOAVServiceRef;

extern IOAVServiceRef _Nullable IOAVServiceCreateWithService(CFAllocatorRef _Nullable allocator, io_service_t service) CF_RETURNS_RETAINED;
extern IOReturn IOAVServiceReadI2C(IOAVServiceRef _Nonnull service, uint32_t chipAddress, uint32_t offset, void * _Nonnull outputBuffer, uint32_t outputBufferSize);
extern IOReturn IOAVServiceWriteI2C(IOAVServiceRef _Nonnull service, uint32_t chipAddress, uint32_t dataAddress, void * _Nonnull inputBuffer, uint32_t inputBufferSize);
extern IOReturn IOAVServiceCopyEDID(IOAVServiceRef _Nonnull service, CFDataRef _Nullable * _Nonnull edid);
// Makes macOS use `edid` for this connection instead of the monitor's own (mode 2), or the
// monitor's own again (mode 0, NULL). Held in memory only; nothing is written to the monitor.
extern IOReturn IOAVServiceSetVirtualEDIDMode(IOAVServiceRef _Nonnull service, uint32_t mode, CFDataRef _Nullable edid);
