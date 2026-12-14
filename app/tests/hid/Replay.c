// Link-time stand-ins for IOKit. No real HID device or input permission is used.
#include "Replay.h"
#include <assert.h>

static bool granted, independent, buttonsPresent = true, scheduled, inputScheduled;
static int discoveries, attempts[3];
static IOHIDManagerRef manager;
static IOHIDDeviceCallback added, removed;
static IOHIDValueCallback input;
static void *addContext, *removeContext, *inputContext;
static CFIndex buttonValue;

static IOHIDDeviceRef handle(ReplayInterface which) {
    const CFStringRef names[] = {CFSTR("other keyboard"), CFSTR("unsupported sibling"), CFSTR("button interface")};
    return (IOHIDDeviceRef)names[which];
}
static ReplayInterface indexOf(IOHIDDeviceRef device) {
    for (int i = keyboard; i <= buttons; ++i)
        if (device == handle(i)) return i;
    abort();
}
static CFNumberRef number(int n) {
    return (CFNumberRef)CFAutorelease(CFNumberCreate(NULL, kCFNumberIntType, &n));
}

void grantAccess(void) { granted = true; }
int discoveryCount(void) { return discoveries; }
bool usesIndependentDevices(void) { return independent; }
int openAttempts(ReplayInterface which) { return attempts[which]; }
void reportMatch(ReplayInterface which) {
    assert(scheduled && added);
    added(addContext, kIOReturnSuccess, manager, handle(which));
}
void unplugButtons(void) {
    buttonsPresent = false;
    removed(removeContext, kIOReturnSuccess, manager, handle(buttons));
}
void plugButtons(void) { buttonsPresent = true; reportMatch(buttons); }
void pressPlayPause(void) {
    assert(inputScheduled && input);
    for (int value = 1; value >= 0; --value) {
        buttonValue = value;
        input(inputContext, kIOReturnSuccess, handle(buttons), (IOHIDValueRef)handle(buttons));
    }
}

IOHIDAccessType IOHIDCheckAccess(IOHIDRequestType type) {
    return granted ? kIOHIDAccessTypeGranted : kIOHIDAccessTypeDenied;
}
IOHIDManagerRef IOHIDManagerCreate(CFAllocatorRef allocator, IOOptionBits options) {
    ++discoveries;
    independent = (options & kIOHIDManagerOptionIndependentDevices) != 0;
    manager = (IOHIDManagerRef)CFDataCreateMutable(NULL, 0);
    return manager;
}
// Reproduce the reported batch failure if the detector opens the entire matching set.
IOReturn IOHIDManagerOpen(IOHIDManagerRef m, IOOptionBits options) { return kIOReturnUnsupported; }
void IOHIDManagerSetDeviceMatchingMultiple(IOHIDManagerRef m, CFArrayRef matching) {}
void IOHIDManagerRegisterDeviceMatchingCallback(IOHIDManagerRef m, IOHIDDeviceCallback cb, void *ctx) {
    added = cb; addContext = ctx;
}
void IOHIDManagerRegisterDeviceRemovalCallback(IOHIDManagerRef m, IOHIDDeviceCallback cb, void *ctx) {
    removed = cb; removeContext = ctx;
}
void IOHIDManagerScheduleWithRunLoop(IOHIDManagerRef m, CFRunLoopRef loop, CFStringRef mode) { scheduled = true; }
void IOHIDManagerUnscheduleFromRunLoop(IOHIDManagerRef m, CFRunLoopRef loop, CFStringRef mode) { scheduled = false; }
CFSetRef IOHIDManagerCopyDevices(IOHIDManagerRef m) {
    const void *devices[] = {handle(keyboard), handle(unsupported), handle(buttons)};
    return CFSetCreate(NULL, devices, buttonsPresent ? 3 : 2, &kCFTypeSetCallBacks);
}
CFTypeRef IOHIDDeviceGetProperty(IOHIDDeviceRef device, CFStringRef key) {
    ReplayInterface i = indexOf(device);
    if (CFEqual(key, CFSTR(kIOHIDVendorIDKey))) return number(0x4c);
    if (CFEqual(key, CFSTR(kIOHIDProductIDKey))) return number(i == keyboard ? 0x322 : 0x315);
    if (CFEqual(key, CFSTR(kIOHIDPrimaryUsagePageKey))) return number(i == keyboard ? 1 : i == buttons ? 12 : 32);
    if (CFEqual(key, CFSTR(kIOHIDPrimaryUsageKey))) return number(i == keyboard ? 6 : i == buttons ? 1 : 224);
    if (CFEqual(key, CFSTR(kIOHIDProductKey))) return (CFTypeRef)device;
    if (CFEqual(key, CFSTR(kIOHIDSerialNumberKey))) return CFSTR("test-remote");
    return NULL;
}
IOReturn IOHIDDeviceOpen(IOHIDDeviceRef device, IOOptionBits options) {
    ReplayInterface i = indexOf(device);
    ++attempts[i];
    if (i != buttons) return kIOReturnUnsupported;
    return options == kIOHIDOptionsTypeSeizeDevice ? kIOReturnExclusiveAccess : kIOReturnSuccess;
}
IOReturn IOHIDDeviceClose(IOHIDDeviceRef device, IOOptionBits options) { return kIOReturnSuccess; }
void IOHIDDeviceRegisterInputValueCallback(IOHIDDeviceRef device, IOHIDValueCallback cb, void *ctx) {
    assert(device == handle(buttons));
    input = cb; inputContext = ctx;
}
void IOHIDDeviceScheduleWithRunLoop(IOHIDDeviceRef d, CFRunLoopRef loop, CFStringRef mode) { inputScheduled = true; }
void IOHIDDeviceUnscheduleFromRunLoop(IOHIDDeviceRef d, CFRunLoopRef loop, CFStringRef mode) { inputScheduled = false; }
IOHIDElementRef IOHIDValueGetElement(IOHIDValueRef value) { return (IOHIDElementRef)value; }
IOHIDDeviceRef IOHIDElementGetDevice(IOHIDElementRef element) { return (IOHIDDeviceRef)element; }
uint32_t IOHIDElementGetUsagePage(IOHIDElementRef element) { return 12; }
uint32_t IOHIDElementGetUsage(IOHIDElementRef element) { return 0xcd; }
CFIndex IOHIDValueGetIntegerValue(IOHIDValueRef value) { return buttonValue; }
