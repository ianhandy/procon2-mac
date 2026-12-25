#include <os/log.h>
#include <DriverKit/DriverKit.h>
#include <HIDDriverKit/HIDDriverKit.h>

#include "VirtualProCon2Device.h"
#include "PadControl.h"

#define LOG(fmt, ...) os_log(OS_LOG_DEFAULT, "VirtualProCon2Device: " fmt, ##__VA_ARGS__)

// Identity is chosen at build time (see VPAD_IDENTITY in project.yml):
//   VPAD_IDENTITY_DUALSENSE=1  Sony DualSense over USB (054C:0CE6). Apple's
//                              Game Controller framework, SDL and browsers
//                              all support it natively.
//   VPAD_IDENTITY_DUALSENSE=0  Wired Switch 2 Pro Controller (057E:2069).
//                              Understood by Steam/SDL only.
#ifndef VPAD_IDENTITY_DUALSENSE
#define VPAD_IDENTITY_DUALSENSE 1
#endif

static const uint8_t kControlReportID = 0x7F;
// Feature report 0x7E: [0x7E, count] asks the driver for that many pads.
static const uint8_t kPadCountReportID = 0x7E;

#if VPAD_IDENTITY_DUALSENSE

// DualSense USB report layout: 64-byte input report 0x01, 48-byte output
// report 0x02, plus the feature reports hosts probe on connect (0x05 IMU
// calibration, 0x09 pairing info, 0x20 firmware info) and our vendor
// feature report 0x7F, the bridge's control channel.
static const uint8_t kReportDescriptor[] = {
    0x05, 0x01,        // Usage Page (Generic Desktop)
    0x09, 0x05,        // Usage (Game Pad)
    0xA1, 0x01,        // Collection (Application)
    0x85, 0x01,        //   Report ID (1)
    0x09, 0x30,        //   Usage (X)   left stick X
    0x09, 0x31,        //   Usage (Y)   left stick Y
    0x09, 0x32,        //   Usage (Z)   right stick X
    0x09, 0x35,        //   Usage (Rz)  right stick Y
    0x09, 0x33,        //   Usage (Rx)  L2
    0x09, 0x34,        //   Usage (Ry)  R2
    0x15, 0x00,        //   Logical Minimum (0)
    0x26, 0xFF, 0x00,  //   Logical Maximum (255)
    0x75, 0x08,        //   Report Size (8)
    0x95, 0x06,        //   Report Count (6)
    0x81, 0x02,        //   Input (Data,Var,Abs)
    0x06, 0x00, 0xFF,  //   Usage Page (Vendor 0xFF00)
    0x09, 0x20,        //   Usage (0x20)  packet counter
    0x95, 0x01,        //   Report Count (1)
    0x81, 0x02,        //   Input (Data,Var,Abs)
    0x05, 0x01,        //   Usage Page (Generic Desktop)
    0x09, 0x39,        //   Usage (Hat switch)
    0x15, 0x00,        //   Logical Minimum (0)
    0x25, 0x07,        //   Logical Maximum (7)
    0x35, 0x00,        //   Physical Minimum (0)
    0x46, 0x3B, 0x01,  //   Physical Maximum (315)
    0x65, 0x14,        //   Unit (Degrees)
    0x75, 0x04,        //   Report Size (4)
    0x95, 0x01,        //   Report Count (1)
    0x81, 0x42,        //   Input (Data,Var,Abs,Null)
    0x65, 0x00,        //   Unit (None)
    0x05, 0x09,        //   Usage Page (Button)
    0x19, 0x01,        //   Usage Minimum (1)
    0x29, 0x0F,        //   Usage Maximum (15)
    0x15, 0x00,        //   Logical Minimum (0)
    0x25, 0x01,        //   Logical Maximum (1)
    0x75, 0x01,        //   Report Size (1)
    0x95, 0x0F,        //   Report Count (15)
    0x81, 0x02,        //   Input (Data,Var,Abs)
    0x06, 0x00, 0xFF,  //   Usage Page (Vendor 0xFF00)
    0x09, 0x21,        //   Usage (0x21)
    0x95, 0x0D,        //   Report Count (13)
    0x81, 0x02,        //   Input (Data,Var,Abs)
    0x09, 0x22,        //   Usage (0x22)  sensors, touch, battery
    0x15, 0x00,        //   Logical Minimum (0)
    0x26, 0xFF, 0x00,  //   Logical Maximum (255)
    0x75, 0x08,        //   Report Size (8)
    0x95, 0x34,        //   Report Count (52)
    0x81, 0x02,        //   Input (Data,Var,Abs)
    0x85, 0x02,        //   Report ID (2)  effects: rumble, LEDs
    0x09, 0x23,        //   Usage (0x23)
    0x95, 0x2F,        //   Report Count (47)
    0x91, 0x02,        //   Output (Data,Var,Abs)
    0x85, 0x05,        //   Report ID (5)  IMU calibration
    0x09, 0x33,        //   Usage (0x33)
    0x95, 0x28,        //   Report Count (40)
    0xB1, 0x02,        //   Feature (Data,Var,Abs)
    0x85, 0x09,        //   Report ID (9)  pairing info
    0x09, 0x24,        //   Usage (0x24)
    0x95, 0x13,        //   Report Count (19)
    0xB1, 0x02,        //   Feature (Data,Var,Abs)
    0x85, 0x20,        //   Report ID (32) firmware info
    0x09, 0x26,        //   Usage (0x26)
    0x95, 0x3F,        //   Report Count (63)
    0xB1, 0x02,        //   Feature (Data,Var,Abs)
    0x85, 0x7E,        //   Report ID (126) pad count request
    0x09, 0x7E,        //   Usage (0x7E)
    0x95, 0x08,        //   Report Count (8)
    0xB1, 0x02,        //   Feature (Data,Var,Abs)
    0x85, 0x7F,        //   Report ID (127) bridge control channel
    0x09, 0x7F,        //   Usage (0x7F)
    0x95, 0x40,        //   Report Count (64)
    0xB1, 0x02,        //   Feature (Data,Var,Abs)
    0xC0,              // End Collection
};

static const uint32_t kVendorID = 0x054C;
static const uint32_t kProductID = 0x0CE6;
static const uint32_t kVersionNumber = 0x0100;
static const char * kProductName = "DualSense Wireless Controller";
static const char * kManufacturer = "Sony Interactive Entertainment";

static void put16(uint8_t * p, int16_t v)
{
    p[0] = static_cast<uint8_t>(v & 0xFF);
    p[1] = static_cast<uint8_t>((v >> 8) & 0xFF);
}

// Static replies to the feature reports a DualSense host reads on connect.
// Returns the reply length including the report ID byte, or 0 if unknown.
static uint32_t staticFeatureReport(uint8_t reportID, uint32_t slot, uint8_t * out, uint32_t capacity)
{
    if (capacity < 64) {
        return 0;
    }
    memset(out, 0, 64);
    out[0] = reportID;
    switch (reportID) {
    case 0x05: {
        // IMU calibration. The bridge forwards gyro at the Switch 2 scale
        // (about 16.43 LSB per deg/s) and accel rescaled to 8192 LSB per g,
        // so advertise reference points that make host calibration a no-op.
        const int16_t gyroRef = 8874;   // raw reading at 540 deg/s
        const int16_t gyroSpeed = 540;
        const int16_t accelRef = 8192;  // raw reading at 1 g
        // [1..6] gyro bias pitch/yaw/roll = 0
        for (int axis = 0; axis < 3; axis++) {
            put16(out + 7 + axis * 4, gyroRef);
            put16(out + 9 + axis * 4, static_cast<int16_t>(-gyroRef));
        }
        put16(out + 19, gyroSpeed);
        put16(out + 21, gyroSpeed);
        for (int axis = 0; axis < 3; axis++) {
            put16(out + 23 + axis * 4, accelRef);
            put16(out + 25 + axis * 4, static_cast<int16_t>(-accelRef));
        }
        return 41;
    }
    case 0x09: {
        // Pairing info: controller MAC in bytes 1..6 (locally administered).
        // Distinct per pad: hosts use it to tell controllers apart.
        const uint8_t mac[6] = { static_cast<uint8_t>(0x69 + slot), 0x20, 0x7E, 0x05, 0x02, 0x02 };
        memcpy(out + 1, mac, sizeof(mac));
        return 20;
    }
    case 0x20: {
        // Firmware info: build date/time strings, version at 44..45.
        memcpy(out + 1, "Jun 10 2021", 11);
        memcpy(out + 12, "07:30:00", 8);
        out[44] = 0x24;
        out[45] = 0x02;
        return 64;
    }
    default:
        return 0;
    }
}

#else // Switch 2 Pro Controller identity

// The wired Switch 2 Pro Controller's USB report descriptor (captured from
// the real device), extended with vendor feature report 0x7F, the bridge's
// control channel.
static const uint8_t kReportDescriptor[] = {
    0x05, 0x01, 0x09, 0x05, 0xa1, 0x01, 0x85, 0x05, 0x05, 0xff, 0x09, 0x01,
    0x15, 0x00, 0x26, 0xff, 0x00, 0x95, 0x3f, 0x75, 0x08, 0x81, 0x02, 0x85,
    0x09, 0x09, 0x01, 0x95, 0x02, 0x81, 0x02, 0x05, 0x09, 0x19, 0x01, 0x29,
    0x15, 0x25, 0x01, 0x95, 0x15, 0x75, 0x01, 0x81, 0x02, 0x95, 0x01, 0x75,
    0x03, 0x81, 0x03, 0x05, 0x01, 0x09, 0x01, 0xa1, 0x00, 0x09, 0x30, 0x09,
    0x31, 0x09, 0x33, 0x09, 0x35, 0x26, 0xff, 0x0f, 0x95, 0x04, 0x75, 0x0c,
    0x81, 0x02, 0xc0, 0x05, 0xff, 0x09, 0x02, 0x26, 0xff, 0x00, 0x95, 0x34,
    0x75, 0x08, 0x81, 0x02, 0x85, 0x02, 0x09, 0x01, 0x95, 0x3f, 0x91, 0x02,
    // Feature report 0x7E: 8 bytes, pad count request
    0x85, 0x7e, 0x09, 0x04, 0x95, 0x08, 0x75, 0x08, 0xb1, 0x02,
    // Feature report 0x7F: 64 bytes vendor control channel
    0x85, 0x7f, 0x09, 0x03, 0x96, 0x40, 0x00, 0x75, 0x08, 0xb1, 0x02,
    0xc0,
};

static const uint32_t kVendorID = 0x057E;
static const uint32_t kProductID = 0x2069;
static const uint32_t kVersionNumber = 0x0201;
static const char * kProductName = "Switch 2 Pro Controller";
static const char * kManufacturer = "Nintendo";

static uint32_t staticFeatureReport(uint8_t, uint32_t, uint8_t *, uint32_t)
{
    return 0;
}

#endif

struct VirtualProCon2Device_IVars {
    // Latest output report from games (rumble/effects), drained by the bridge.
    uint8_t rumble[64];
    uint32_t rumbleLength = 0;
    uint64_t rumbleSeq = 0; // increments on every new output report
    uint32_t slot = 0;      // which pad this is, 0...kMaxPads-1
};

// The slot number comes from the properties this pad was created with.
static uint32_t readSlot(IOService * service)
{
    uint32_t slot = 0;
    OSDictionary * properties = nullptr;
    if (service->CopyProperties(&properties) == kIOReturnSuccess && properties) {
        if (auto number = OSDynamicCast(OSNumber, properties->getObject("VPadSlot"))) {
            slot = number->unsigned32BitValue();
        }
        properties->release();
    }
    return slot < kMaxPads ? slot : 0;
}

bool VirtualProCon2Device::init()
{
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(VirtualProCon2Device_IVars, 1);
    return ivars != nullptr;
}

void VirtualProCon2Device::free()
{
    IOSafeDeleteNULL(ivars, VirtualProCon2Device_IVars, 1);
    super::free();
}

OSDictionary * VirtualProCon2Device::newDeviceDescription(void)
{
    auto dict = OSDictionary::withCapacity(10);
    if (!dict) {
        return nullptr;
    }
    const uint32_t slot = readSlot(this);
    ivars->slot = slot;

    struct Entry { const char * key; uint32_t value; };
    const Entry numbers[] = {
        { "VendorID", kVendorID },
        { "ProductID", kProductID },
        { "VersionNumber", kVersionNumber },
        { "CountryCode", 0 },
        // A stable, nonzero location keeps apps from treating the pad as
        // hotplug churn across bridge restarts.
        { "LocationID", 0x50433201 + slot },
    };
    for (auto & e : numbers) {
        if (auto n = OSNumber::withNumber(e.value, 32)) {
            dict->setObject(e.key, n);
            n->release();
        }
    }

    // The bridge finds the virtual pads by serial number: the first is
    // "procon2-virtual", the others "procon2-virtual-2" and up.
    char serial[32] = "procon2-virtual";
    if (slot > 0) {
        const size_t end = strlen(serial);
        serial[end] = '-';
        serial[end + 1] = static_cast<char>('1' + slot); // slots 1...3 -> "2"..."4"
        serial[end + 2] = '\0';
    }
    struct SEntry { const char * key; const char * value; };
    const SEntry strings[] = {
        { "Transport", "USB" },
        { "Product", kProductName },
        { "Manufacturer", kManufacturer },
        { "SerialNumber", serial },
    };
    for (auto & s : strings) {
        if (auto str = OSString::withCString(s.value)) {
            dict->setObject(s.key, str);
            str->release();
        }
    }

    dict->setObject("RegisterService", kOSBooleanTrue);
    return dict;
}

OSData * VirtualProCon2Device::newReportDescriptor(void)
{
    return OSData::withBytes(kReportDescriptor, sizeof(kReportDescriptor));
}

kern_return_t VirtualProCon2Device::setReport(IOMemoryDescriptor * report,
                                              IOHIDReportType reportType,
                                              IOOptionBits options,
                                              uint32_t completionTimeout,
                                              OSAction * action)
{
    kern_return_t result = kIOReturnSuccess;

    uint64_t address = 0;
    uint64_t length = 0;
    IOMemoryMap * map = nullptr;
    if (report && report->CreateMapping(0, 0, 0, 0, 0, &map) == kIOReturnSuccess && map) {
        address = map->GetAddress();
        length = map->GetLength();
        const uint8_t * bytes = reinterpret_cast<const uint8_t *>(address);

        if (address && length >= 2) {
            if (reportType == kIOHIDReportTypeFeature && bytes[0] == kControlReportID) {
                // Control channel: bytes[1..] wrap a full input report
                // (starting with its own report ID). Republish as input.
                uint64_t inner = length - 1 > 64 ? 64 : length - 1;
                uint8_t copy[64] = {};
                memcpy(copy, bytes + 1, inner);

                IOBufferMemoryDescriptor * buffer = nullptr;
                if (IOBufferMemoryDescriptor::Create(kIOMemoryDirectionInOut, inner, 0, &buffer)
                        == kIOReturnSuccess) {
                    uint64_t bufAddr = 0, bufLen = 0;
                    buffer->Map(0, 0, 0, 0, &bufAddr, &bufLen);
                    if (bufAddr) {
                        memcpy(reinterpret_cast<void *>(bufAddr), copy, inner);
                        result = handleReport(mach_absolute_time(), buffer,
                                              static_cast<uint32_t>(inner),
                                              kIOHIDReportTypeInput, 0);
                    }
                    buffer->release();
                }
            } else if (reportType == kIOHIDReportTypeFeature && bytes[0] == kPadCountReportID) {
                VirtualProCon2RequestPadCount(bytes[1]);
            } else if (reportType == kIOHIDReportTypeOutput) {
                // Rumble/effects from games: queue for the bridge to drain.
                uint64_t copyLen = length > sizeof(ivars->rumble) ? sizeof(ivars->rumble) : length;
                memcpy(ivars->rumble, bytes, copyLen);
                ivars->rumbleLength = static_cast<uint32_t>(copyLen);
                ivars->rumbleSeq++;
            }
            // Other feature writes from hosts are accepted and ignored.
        }
        map->release();
    }

    if (action) {
        CompleteReport(action, result, 0);
    }
    return result;
}

kern_return_t VirtualProCon2Device::getReport(IOMemoryDescriptor * report,
                                              IOHIDReportType reportType,
                                              IOOptionBits options,
                                              uint32_t completionTimeout,
                                              OSAction * action)
{
    kern_return_t result = kIOReturnUnsupported;
    uint32_t replyLength = 0;

    if (reportType == kIOHIDReportTypeFeature && report) {
        const uint8_t reportID = static_cast<uint8_t>(options & 0xFF);
        uint64_t address = 0;
        IOMemoryMap * map = nullptr;
        if (report->CreateMapping(0, 0, 0, 0, 0, &map) == kIOReturnSuccess && map) {
            address = map->GetAddress();
            uint64_t length = map->GetLength();
            uint8_t * out = reinterpret_cast<uint8_t *>(address);

            if (address && length >= 2 && reportID != 0 && reportID != kControlReportID
                    && reportID != kPadCountReportID) {
                uint8_t reply[64];
                uint32_t n = staticFeatureReport(reportID, ivars->slot, reply, sizeof(reply));
                if (n > 0) {
                    if (n > length) {
                        n = static_cast<uint32_t>(length);
                    }
                    memcpy(out, reply, n);
                    replyLength = n;
                    result = kIOReturnSuccess;
                }
            } else if (address && length >= 10 && reportID != kPadCountReportID) {
                // Control channel layout: [0]=0x7F, [1]=output report length,
                // [2..9]=sequence, [10..]=latest output report bytes.
                memset(out, 0, length);
                out[0] = kControlReportID;
                out[1] = static_cast<uint8_t>(ivars->rumbleLength);
                memcpy(out + 2, &ivars->rumbleSeq, sizeof(ivars->rumbleSeq));
                uint64_t space = length - 10;
                uint64_t copyLen = ivars->rumbleLength > space ? space : ivars->rumbleLength;
                memcpy(out + 10, ivars->rumble, copyLen);
                replyLength = static_cast<uint32_t>(length);
                result = kIOReturnSuccess;
            }
            map->release();
        }
    }

    if (action) {
        CompleteReport(action, result, replyLength);
    }
    return result;
}
