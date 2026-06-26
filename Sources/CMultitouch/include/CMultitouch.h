#ifndef CMULTITOUCH_H
#define CMULTITOUCH_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum CMDSwipePhase: int32_t {
    CMDSwipePhaseBegin = 0,
    CMDSwipePhaseUpdate = 1,
    CMDSwipePhaseEnd = 2,
    CMDSwipePhaseCancel = 3,
    CMDSwipePhaseTap = 4,
} CMDSwipePhase;

typedef void (*CMDSwipeCallback)(CMDSwipePhase phase, double deltaX, double deltaY, void *context);

bool CMDSwipeMonitorStart(CMDSwipeCallback callback, void *context);
void CMDSwipeMonitorStop(void);

#ifdef __cplusplus
}
#endif

#endif
