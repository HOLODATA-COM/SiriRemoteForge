#include <IOKit/hid/IOHIDLib.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include "../ring/Devices.h"

typedef enum { keyboard, unsupported, buttons, digitizer, peerButtons, interfaceCount } ReplayInterface;
void grantAccess(void);
int discoveryCount(void);
bool usesIndependentDevices(void);
void reportMatch(ReplayInterface which);
void setInterfacePresent(ReplayInterface which, bool present);
void allowExclusiveButtons(void);
void pressPlayPause(void);
void setSelectPressed(ReplayInterface which, bool pressed);
int openAttempts(ReplayInterface which);
int exclusiveAttempts(ReplayInterface which);
