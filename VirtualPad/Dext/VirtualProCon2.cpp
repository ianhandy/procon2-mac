#include <os/log.h>
#include <DriverKit/DriverKit.h>

#include "VirtualProCon2.h"
#include "PadControl.h"

#define LOG(fmt, ...) os_log(OS_LOG_DEFAULT, "VirtualProCon2: " fmt, ##__VA_ARGS__)

struct VirtualProCon2_IVars {
    IOService * devices[kMaxPads];
    uint32_t count;
};

// The one root instance, for pad-count requests coming from the pads.
static VirtualProCon2 * gRoot = nullptr;

// One properties dictionary per slot in the personality (Info.plist); each
// carries its slot number in VPadSlot.
static const char * const kSlotPropertyKeys[kMaxPads] = {
    "VirtualDeviceProperties",
    "VirtualDeviceProperties1",
    "VirtualDeviceProperties2",
    "VirtualDeviceProperties3",
};

void VirtualProCon2RequestPadCount(uint32_t count)
{
    VirtualProCon2 * root = gRoot;
    if (!root) {
        return;
    }
    IODispatchQueue * queue = nullptr;
    if (root->CopyDispatchQueue(kIOServiceDefaultQueueName, &queue) != kIOReturnSuccess || !queue) {
        return;
    }
    queue->DispatchAsync(^{
        if (gRoot) {
            gRoot->setPadCount(count);
        }
    });
    queue->release();
}

void VirtualProCon2::setPadCount(uint32_t count)
{
    if (!ivars) {
        return;
    }
    if (count < 1) {
        count = 1;
    }
    if (count > kMaxPads) {
        count = kMaxPads;
    }

    while (ivars->count < count) {
        IOService * device = nullptr;
        kern_return_t ret = Create(this, kSlotPropertyKeys[ivars->count], &device);
        if (ret != kIOReturnSuccess || !device) {
            LOG("failed to create pad %u: 0x%x", ivars->count, ret);
            break;
        }
        ivars->devices[ivars->count] = device;
        ivars->count++;
    }
    while (ivars->count > count) {
        ivars->count--;
        IOService * device = ivars->devices[ivars->count];
        ivars->devices[ivars->count] = nullptr;
        if (device) {
            device->Terminate(0);
            device->release();
        }
    }
    LOG("pad count is now %u", ivars->count);
}

kern_return_t IMPL(VirtualProCon2, Start)
{
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    ivars = IONewZero(VirtualProCon2_IVars, 1);
    if (!ivars) {
        return kIOReturnNoMemory;
    }

    // The first pad lives as long as the driver does. The bridge talks to
    // the pads through plain HID reports: no user client, no entitlements.
    setPadCount(1);
    if (ivars->count < 1) {
        LOG("failed to create the first virtual gamepad");
        return kIOReturnError;
    }
    gRoot = this;

    RegisterService();
    LOG("root service started; virtual gamepad created");
    return kIOReturnSuccess;
}

kern_return_t IMPL(VirtualProCon2, Stop)
{
    gRoot = nullptr;
    if (ivars) {
        for (uint32_t i = 0; i < kMaxPads; i++) {
            if (ivars->devices[i]) {
                ivars->devices[i]->Terminate(0);
                OSSafeReleaseNULL(ivars->devices[i]);
            }
        }
    }
    IOSafeDeleteNULL(ivars, VirtualProCon2_IVars, 1);
    LOG("root service stopped");
    return Stop(provider, SUPERDISPATCH);
}
