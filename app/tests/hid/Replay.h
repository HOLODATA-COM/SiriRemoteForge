#include <IOKit/hid/IOHIDLib.h>
#include <IOKit/hidsystem/IOHIDLib.h>

typedef enum { keyboard, unsupported, buttons } ReplayInterface;
void grantAccess(void);
int discoveryCount(void);
bool usesIndependentDevices(void);
void reportMatch(ReplayInterface which);
void unplugButtons(void);
void plugButtons(void);
void pressPlayPause(void);
int openAttempts(ReplayInterface which);
