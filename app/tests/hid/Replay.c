// Link-time stand-ins for IOKit. No real HID device or input permission is used.
#include "Replay.h"
#include <assert.h>

static bool granted, independent, scheduled, exclusiveButtonsAllowed;
static bool present[interfaceCount] = {[keyboard] = true, [unsupported] = true, [buttons] = true};
static int discoveries, attempts[interfaceCount], seizures[interfaceCount];
static IOHIDManagerRef manager;
static IOHIDDeviceCallback added, removed;
static void *addContext, *removeContext;
static struct {
    IOHIDValueCallback callback;
    void *context;
    bool scheduled;
} inputs[interfaceCount];
static CFIndex buttonValue;
static uint32_t buttonUsage;

static IOHIDDeviceRef handle(ReplayInterface which) {
    const CFStringRef names[] = {CFSTR("other keyboard"), CFSTR("unsupported sibling"),
                                 CFSTR("button interface"), CFSTR("clickpad digitizer"),
                                 CFSTR("peer button interface")};
    return (IOHIDDeviceRef)names[which];
}
static ReplayInterface indexOf(IOHIDDeviceRef device) {
    for (int i = keyboard; i < interfaceCount; ++i)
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
int exclusiveAttempts(ReplayInterface which) { return seizures[which]; }
void allowExclusiveButtons(void) { exclusiveButtonsAllowed = true; }
void setInterfacePresent(ReplayInterface which, bool connected) {
    present[which] = connected;
    if (!scheduled) return;
    if (connected) reportMatch(which);
    else removed(removeContext, kIOReturnSuccess, manager, handle(which));
}
void reportMatch(ReplayInterface which) {
    assert(scheduled && added);
    added(addContext, kIOReturnSuccess, manager, handle(which));
}
static void sendButton(ReplayInterface which, uint32_t usage, bool pressed) {
    assert(inputs[which].scheduled && inputs[which].callback);
    buttonUsage = usage;
    buttonValue = pressed;
    inputs[which].callback(inputs[which].context, kIOReturnSuccess, handle(which), (IOHIDValueRef)handle(which));
}
void pressPlayPause(void) {
    sendButton(buttons, 0xcd, true);
    sendButton(buttons, 0xcd, false);
}
void setSelectPressed(ReplayInterface which, bool pressed) { sendButton(which, 0x41, pressed); }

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
    const void *devices[interfaceCount];
    CFIndex count = 0;
    for (int i = 0; i < interfaceCount; ++i)
        if (present[i]) devices[count++] = handle(i);
    return CFSetCreate(NULL, devices, count, &kCFTypeSetCallBacks);
}
CFTypeRef IOHIDDeviceGetProperty(IOHIDDeviceRef device, CFStringRef key) {
    ReplayInterface i = indexOf(device);
    if (CFEqual(key, CFSTR(kIOHIDVendorIDKey))) return number(0x4c);
    if (CFEqual(key, CFSTR(kIOHIDProductIDKey))) return number(i == keyboard ? 0x322 : 0x315);
    const int pages[] = {[keyboard] = 1, [unsupported] = 32, [buttons] = 12, [digitizer] = 13, [peerButtons] = 12};
    const int usages[] = {[keyboard] = 6, [unsupported] = 224, [buttons] = 1, [digitizer] = 1, [peerButtons] = 1};
    if (CFEqual(key, CFSTR(kIOHIDPrimaryUsagePageKey))) return number(pages[i]);
    if (CFEqual(key, CFSTR(kIOHIDPrimaryUsageKey))) return number(usages[i]);
    if (CFEqual(key, CFSTR(kIOHIDProductKey))) return (CFTypeRef)device;
    if (CFEqual(key, CFSTR(kIOHIDSerialNumberKey)))
        return i == peerButtons ? CFSTR("test-peer") : CFSTR("test-remote");
    return NULL;
}
IOReturn IOHIDDeviceOpen(IOHIDDeviceRef device, IOOptionBits options) {
    ReplayInterface i = indexOf(device);
    ++attempts[i];
    bool exclusive = (options & kIOHIDOptionsTypeSeizeDevice) != 0;
    if (exclusive) ++seizures[i];
    if (i == digitizer) return kIOReturnSuccess;
    if (i != buttons && i != peerButtons) return kIOReturnUnsupported;
    return exclusive && !exclusiveButtonsAllowed ? kIOReturnExclusiveAccess : kIOReturnSuccess;
}
IOReturn IOHIDDeviceClose(IOHIDDeviceRef device, IOOptionBits options) { return kIOReturnSuccess; }
void IOHIDDeviceRegisterInputValueCallback(IOHIDDeviceRef device, IOHIDValueCallback cb, void *ctx) {
    inputs[indexOf(device)].callback = cb;
    inputs[indexOf(device)].context = ctx;
}
void IOHIDDeviceScheduleWithRunLoop(IOHIDDeviceRef d, CFRunLoopRef loop, CFStringRef mode) {
    inputs[indexOf(d)].scheduled = true;
}
void IOHIDDeviceUnscheduleFromRunLoop(IOHIDDeviceRef d, CFRunLoopRef loop, CFStringRef mode) {
    inputs[indexOf(d)].scheduled = false;
}
IOHIDElementRef IOHIDValueGetElement(IOHIDValueRef value) { return (IOHIDElementRef)value; }
IOHIDDeviceRef IOHIDElementGetDevice(IOHIDElementRef element) { return (IOHIDDeviceRef)element; }
uint32_t IOHIDElementGetUsagePage(IOHIDElementRef element) { return 12; }
uint32_t IOHIDElementGetUsage(IOHIDElementRef element) { return buttonUsage; }
CFIndex IOHIDValueGetIntegerValue(IOHIDValueRef value) { return buttonValue; }
