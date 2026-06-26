#include "CMultitouch.h"

#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <math.h>
#include <stddef.h>

#define CMD_MAX_TOUCH_DEVICES 16

typedef void *MTDeviceRef;

typedef struct {
    float x;
    float y;
} MTPoint;

typedef struct {
    MTPoint position;
    MTPoint velocity;
} MTVector;

typedef struct {
    int frame;
    double timestamp;
    int identifier;
    int state;
    int fingerID;
    int handID;
    MTVector normalized;
    float size;
    int zero1;
    float angle;
    float majorAxis;
    float minorAxis;
    MTVector mm;
    int zero2[2];
    float density;
} Finger;

typedef int (*MTContactCallbackFunction)(int, Finger *, int, double, int);
typedef CFArrayRef (*MTDeviceCreateListFunction)(void);
typedef void (*MTRegisterContactFrameCallbackFunction)(MTDeviceRef, MTContactCallbackFunction);
typedef int (*MTDeviceStartFunction)(MTDeviceRef, int);
typedef int (*MTDeviceStopFunction)(MTDeviceRef);

static void *gFramework = NULL;
static MTDeviceCreateListFunction gCreateList = NULL;
static MTRegisterContactFrameCallbackFunction gRegisterCallback = NULL;
static MTDeviceStartFunction gStartDevice = NULL;
static MTDeviceStopFunction gStopDevice = NULL;

static MTDeviceRef gDevices[CMD_MAX_TOUCH_DEVICES];
static CFIndex gDeviceCount = 0;
static CFArrayRef gDeviceList = NULL;
static CMDSwipeCallback gCallback = NULL;
static void *gContext = NULL;

static bool gTracking = false;
static double gStartX = 0.0;
static double gStartY = 0.0;
static double gLastDX = 0.0;
static double gLastDY = 0.0;

static bool gTapTracking = false;
static double gTapStartTime = 0.0;
static double gTapStartX = 0.0;
static double gTapStartY = 0.0;
static double gTapMaxMovement = 0.0;
static double gTapSuppressedUntil = 0.0;

static const double CMD_TAP_MAX_DURATION = 0.30;
static const double CMD_TAP_MAX_MOVEMENT = 0.035;
static const double CMD_TAP_SUPPRESS_AFTER_SWIPE = 0.25;

static bool load_framework(void) {
    if (gFramework) { return true; }

    gFramework = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY);
    if (!gFramework) { return false; }

    gCreateList = (MTDeviceCreateListFunction)dlsym(gFramework, "MTDeviceCreateList");
    gRegisterCallback = (MTRegisterContactFrameCallbackFunction)dlsym(gFramework, "MTRegisterContactFrameCallback");
    gStartDevice = (MTDeviceStartFunction)dlsym(gFramework, "MTDeviceStart");
    gStopDevice = (MTDeviceStopFunction)dlsym(gFramework, "MTDeviceStop");

    return gCreateList && gRegisterCallback && gStartDevice;
}

static void centroid(Finger *fingers, int count, double *x, double *y) {
    double sx = 0.0;
    double sy = 0.0;
    for (int i = 0; i < count; i++) {
        sx += fingers[i].normalized.position.x;
        sy += fingers[i].normalized.position.y;
    }
    *x = sx / (double)count;
    *y = sy / (double)count;
}

static void finish_tap_if_needed(CMDSwipeCallback callback, double now, int fingerCount) {
    if (!gTapTracking) { return; }

    double duration = now - gTapStartTime;
    bool isTap = fingerCount == 0 &&
                 duration >= 0.01 &&
                 duration <= CMD_TAP_MAX_DURATION &&
                 gTapMaxMovement <= CMD_TAP_MAX_MOVEMENT;
    gTapTracking = false;

    if (isTap) {
        callback(CMDSwipePhaseTap, 0.0, 0.0, gContext);
    }
}

static int contact_callback(int device, Finger *fingers, int fingerCount, double timestamp, int frame) {
    (void)device;
    (void)frame;

    CMDSwipeCallback callback = gCallback;
    if (!callback) { return 0; }

    double now = timestamp > 0.0 ? timestamp : CFAbsoluteTimeGetCurrent();

    if (fingerCount == 3 && fingers) {
        gTapTracking = false;
        double x = 0.0;
        double y = 0.0;
        centroid(fingers, fingerCount, &x, &y);

        if (!gTracking) {
            gTracking = true;
            gStartX = x;
            gStartY = y;
            gLastDX = 0.0;
            gLastDY = 0.0;
            callback(CMDSwipePhaseBegin, 0.0, 0.0, gContext);
            return 0;
        }

        gLastDX = x - gStartX;
        gLastDY = y - gStartY;
        callback(CMDSwipePhaseUpdate, gLastDX, gLastDY, gContext);
        return 0;
    }

    if (gTracking) {
        gTracking = false;
        callback(CMDSwipePhaseEnd, gLastDX, gLastDY, gContext);
        gLastDX = 0.0;
        gLastDY = 0.0;
        gTapTracking = false;
        gTapSuppressedUntil = now + CMD_TAP_SUPPRESS_AFTER_SWIPE;
        return 0;
    }

    if (fingerCount == 1 && fingers && now >= gTapSuppressedUntil) {
        double x = fingers[0].normalized.position.x;
        double y = fingers[0].normalized.position.y;
        if (!gTapTracking) {
            gTapTracking = true;
            gTapStartTime = now;
            gTapStartX = x;
            gTapStartY = y;
            gTapMaxMovement = 0.0;
        } else {
            double movement = hypot(x - gTapStartX, y - gTapStartY);
            if (movement > gTapMaxMovement) { gTapMaxMovement = movement; }
        }
    } else {
        finish_tap_if_needed(callback, now, fingerCount);
    }

    return 0;
}

bool CMDSwipeMonitorStart(CMDSwipeCallback callback, void *context) {
    if (!callback || !load_framework()) { return false; }

    if (gDeviceCount > 0) {
        gCallback = callback;
        gContext = context;
        return true;
    }

    CFArrayRef devices = gCreateList();
    if (!devices) { return false; }

    CFIndex count = CFArrayGetCount(devices);
    if (count <= 0) {
        CFRelease(devices);
        return false;
    }

    if (count > CMD_MAX_TOUCH_DEVICES) { count = CMD_MAX_TOUCH_DEVICES; }

    gCallback = callback;
    gContext = context;
    gDeviceList = devices;
    gDeviceCount = count;

    for (CFIndex i = 0; i < count; i++) {
        MTDeviceRef device = (MTDeviceRef)CFArrayGetValueAtIndex(devices, i);
        gDevices[i] = device;
        gRegisterCallback(device, contact_callback);
        gStartDevice(device, 0);
    }

    return true;
}

void CMDSwipeMonitorStop(void) {
    for (CFIndex i = 0; i < gDeviceCount; i++) {
        if (gStopDevice && gDevices[i]) {
            gStopDevice(gDevices[i]);
        }
        gDevices[i] = NULL;
    }
    gDeviceCount = 0;
    gTracking = false;
    gTapTracking = false;
    gCallback = NULL;
    gContext = NULL;

    if (gDeviceList) {
        CFRelease(gDeviceList);
        gDeviceList = NULL;
    }
}
