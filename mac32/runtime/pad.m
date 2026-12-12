// game controllers, through Apple's GameController framework.
//
// The host side of controller support. It knows nothing about any particular game: it keeps up to four connected
// controllers in numbered slots and hands out their state in the layout Windows games expect (XInput: 16 button
// bits, two 0-255 triggers, four -32768..32767 stick axes). A game project connects this to its engine, usually by
// replacing the game's own "read controller" function (see H_XInputGetState in BioShock Infinite's game32.c).
//
// GameController covers Xbox, PlayStation, Switch Pro and MFi controllers, wired or Bluetooth, with one code path.
// macOS delivers their input on the main thread while the app is in front; each change is copied into a small
// snapshot under a lock, and the game's thread reads the snapshot. Nothing here blocks or polls hardware.
//
// Rumble goes through CoreHaptics when the game sets rt32_game.pad_rumble; otherwise host_pad_rumble only reports
// whether a controller is there.
// For unattended test runs, host_pad_script() presses buttons in slot 0 (RT32_INPUT "frame:pad:0x1000").
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
#include "game32.h"

#define PAD_SLOTS 4
// XInput button bits
enum {
    PAD_UP = 0x0001,
    PAD_DOWN = 0x0002,
    PAD_LEFT = 0x0004,
    PAD_RIGHT = 0x0008,
    PAD_START = 0x0010,
    PAD_BACK = 0x0020,
    PAD_LSTICK = 0x0040,
    PAD_RSTICK = 0x0080,
    PAD_LB = 0x0100,
    PAD_RB = 0x0200,
    PAD_A = 0x1000,
    PAD_B = 0x2000,
    PAD_X = 0x4000,
    PAD_Y = 0x8000
};

static os_unfair_lock pad_lock = OS_UNFAIR_LOCK_INIT;
static Rt32Pad pad_state[PAD_SLOTS];   // latest state per slot (guarded by pad_lock)
static int pad_present[PAD_SLOTS];   // slot has a controller (guarded by pad_lock)
static GCController *pad_controller[PAD_SLOTS];   // main thread only
static int pad_started;

static int16_t stick_axis(float v) {
    if (v > 1)
        v = 1;
    if (v < -1)
        v = -1;
    return (int16_t)(v * 32767.0f);
}
static uint8_t trigger_value(float v) {
    if (v > 1)
        v = 1;
    if (v < 0)
        v = 0;
    return (uint8_t)(v * 255.0f + 0.5f);
}
// Main thread: copy the controller's current values into its slot's snapshot.
static void pad_capture(int slot, GCExtendedGamepad *gamepad) {
    Rt32Pad state = { 0 };
    uint16_t buttons = 0;
    if (gamepad.dpad.up.isPressed)
        buttons |= PAD_UP;
    if (gamepad.dpad.down.isPressed)
        buttons |= PAD_DOWN;
    if (gamepad.dpad.left.isPressed)
        buttons |= PAD_LEFT;
    if (gamepad.dpad.right.isPressed)
        buttons |= PAD_RIGHT;
    if (gamepad.buttonMenu.isPressed)
        buttons |= PAD_START;
    if (gamepad.buttonOptions && gamepad.buttonOptions.isPressed)
        buttons |= PAD_BACK;
    if (gamepad.leftThumbstickButton && gamepad.leftThumbstickButton.isPressed)
        buttons |= PAD_LSTICK;
    if (gamepad.rightThumbstickButton && gamepad.rightThumbstickButton.isPressed)
        buttons |= PAD_RSTICK;
    if (gamepad.leftShoulder.isPressed)
        buttons |= PAD_LB;
    if (gamepad.rightShoulder.isPressed)
        buttons |= PAD_RB;
    if (gamepad.buttonA.isPressed)
        buttons |= PAD_A;
    if (gamepad.buttonB.isPressed)
        buttons |= PAD_B;
    if (gamepad.buttonX.isPressed)
        buttons |= PAD_X;
    if (gamepad.buttonY.isPressed)
        buttons |= PAD_Y;
    state.buttons = buttons;
    state.lt = trigger_value(gamepad.leftTrigger.value);
    state.rt = trigger_value(gamepad.rightTrigger.value);
    state.lx = stick_axis(gamepad.leftThumbstick.xAxis.value);
    state.ly = stick_axis(gamepad.leftThumbstick.yAxis.value);
    state.rx = stick_axis(gamepad.rightThumbstick.xAxis.value);
    state.ry = stick_axis(gamepad.rightThumbstick.yAxis.value);
    os_unfair_lock_lock(&pad_lock);
    state.packet = pad_state[slot].packet + 1;   // XInput's "something changed" counter
    pad_state[slot] = state;
    os_unfair_lock_unlock(&pad_lock);
    // RT32_PAD_LOG=1: log every change of a controller's state
    if (getenv("RT32_PAD_LOG"))
        fprintf(stderr, "[pad] slot %d: buttons %04x  LT %3u RT %3u  L %6d,%6d  R %6d,%6d\n", slot, state.buttons,
                state.lt, state.rt, state.lx, state.ly, state.rx, state.ry);
}
// Main thread: a controller appeared. Give it the first free slot and follow its changes.
static void pad_attach(GCController *controller) {
    GCExtendedGamepad *gamepad = controller.extendedGamepad;
    if (!gamepad) {
        fprintf(stderr, "[pad] ignored \"%s\": not a full gamepad (no extended profile)\n",
                controller.vendorName.UTF8String ?: "?");
        return;
    }
    int slot = -1;
    for (int i = 0; i < PAD_SLOTS; i++) {
        if (pad_controller[i] == controller)
            return;   // already attached
        if (slot < 0 && !pad_controller[i])
            slot = i;
    }
    if (slot < 0) {
        fprintf(stderr, "[pad] no free slot for \"%s\"\n", controller.vendorName.UTF8String ?: "?");
        return;
    }
    pad_controller[slot] = controller;
    controller.playerIndex = (GCControllerPlayerIndex)slot;   // lights the matching player LED where the pad has one
    os_unfair_lock_lock(&pad_lock);
    pad_present[slot] = 1;
    os_unfair_lock_unlock(&pad_lock);
    gamepad.valueChangedHandler = ^(GCExtendedGamepad *changed, GCControllerElement *element) {
        pad_capture(slot, changed);
    };
    pad_capture(slot, gamepad);
    fprintf(stderr, "[pad] controller connected in slot %d: %s (%s)\n", slot, controller.vendorName.UTF8String ?: "?",
            controller.productCategory.UTF8String ?: "?");
}
static void rumble_release(int slot);
static void pad_detach(GCController *controller) {
    for (int i = 0; i < PAD_SLOTS; i++)
        if (pad_controller[i] == controller) {
            rumble_release(i);
            pad_controller[i] = nil;
            os_unfair_lock_lock(&pad_lock);
            pad_present[i] = 0;
            uint32_t packet = pad_state[i].packet + 1;
            pad_state[i] = (Rt32Pad){ .packet = packet };
            os_unfair_lock_unlock(&pad_lock);
            fprintf(stderr, "[pad] controller in slot %d disconnected\n", i);
        }
}
// Any thread: start watching for controllers (once). The work itself happens on the main thread.
static void pad_start(void) {
    if (__atomic_exchange_n(&pad_started, 1, __ATOMIC_SEQ_CST))
        return;
    // RT32_NO_PAD=1: no controller support
    if (getenv("RT32_NO_PAD")) {
        fprintf(stderr, "[pad] controller support switched off (RT32_NO_PAD)\n");
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        NSNotificationCenter *notifications = [NSNotificationCenter defaultCenter];
        [notifications addObserverForName:GCControllerDidConnectNotification
                                   object:nil
                                    queue:[NSOperationQueue mainQueue]
                               usingBlock:^(NSNotification *n) {
                                   pad_attach(n.object);
                               }];
        [notifications addObserverForName:GCControllerDidDisconnectNotification
                                   object:nil
                                    queue:[NSOperationQueue mainQueue]
                               usingBlock:^(NSNotification *n) {
                                   pad_detach(n.object);
                               }];
        NSArray<GCController *> *connected = [GCController controllers];
        fprintf(stderr, "[pad] watching for controllers (%d connected now)\n", (int)connected.count);
        for (GCController *controller in connected)
            pad_attach(controller);
    });
}

// Scripted button presses for unattended test runs (RT32_INPUT "frame:pad:0x1000" = press A): the buttons are held
// in slot 0 for the next `reads` polls by the game, on top of whatever a real controller there is doing. Slot 0
// reports "connected" while a scripted press is in progress even with no controller attached.
static uint16_t pad_script_buttons;
static int pad_script_reads;
static uint32_t pad_script_packet;
void host_pad_script(uint16_t buttons, int reads) {
    os_unfair_lock_lock(&pad_lock);
    pad_script_buttons = buttons;
    pad_script_reads = reads;
    pad_script_packet++;
    os_unfair_lock_unlock(&pad_lock);
}

int host_pad_read(int index, Rt32Pad *out) {
    pad_start();
    if (index < 0 || index >= PAD_SLOTS)
        return 0;
    os_unfair_lock_lock(&pad_lock);
    int here = pad_present[index];
    Rt32Pad state = here ? pad_state[index] : (Rt32Pad){ 0 };
    if (index == 0 && (pad_script_reads > 0 || pad_script_buttons)) {
        if (pad_script_reads > 0) {
            state.buttons |= pad_script_buttons;
            here = 1;
            if (out && --pad_script_reads == 0) {   // released: one more state change
                pad_script_buttons = 0;
                pad_script_packet++;
            }
        }
    }
    state.packet += pad_script_packet;
    if (here && out)
        *out = state;
    os_unfair_lock_unlock(&pad_lock);
    return here;
}
// ---- rumble ----
// The game asks for two motor strengths per slot (XInput: left = low-frequency, right = high-frequency), from its own
// thread. The request is stored under pad_lock and applied on the main thread, where the controllers live.
// A controller whose haptics have a left and a right handle (Xbox, DualSense) gets one CoreHaptics engine per handle,
// so each motor follows its own strength; any other gets one engine at the stronger of the two.
//
// How a strength is played: each motor gets a new engine with one long continuous event at that intensity, sent as
// AHAP data (playPatternFromData). To change or stop it, all of the slot's engines are released, and new ones are
// made for the next strength. The usual way, an advanced player whose intensity changes while it plays, doesn't work:
//  - On macOS 27.3, gamecontrollerd refuses any pattern built from CHHapticEvent objects (its XPC interface doesn't
//    allow the class, so it drops the connection: "Couldn't communicate with a helper application"). AHAP data
//    goes through another path that works.
//  - A pattern played from data can't be stopped by the app, not even by stopping its engine: it runs to its end.
//    gamecontrollerd stops a controller's haptics when the last engine connected to it goes away, so releasing every
//    engine of the slot is what stops it. The engines are made and released inside an autorelease pool: one that
//    lingers in an outer pool keeps its connection open, and its pattern keeps playing.
// Each change drops the motors for a moment, so a strength that changes every frame is applied at most every
// RUMBLE_MIN_INTERVAL, and changes smaller than RUMBLE_MIN_STEP are ignored. Starting and stopping are always applied
// at once. Nothing is connected while the game asks for 0, which keeps gamecontrollerd idle (see RT_HAPTICS in
// docs/diagnostics.md). RT_HAPTICS=off never touches CoreHaptics: input keeps working, rumble does not.

#define RUMBLE_MIN_INTERVAL 0.1   // seconds between two changes of strength while the motors run
#define RUMBLE_MIN_STEP 0.05f   // smaller changes of strength are not worth the restart
// XInput strengths feel a little weak as CoreHaptics intensities, so they are lifted along a curve: 0.25 plays as
// 0.33, 0.5 as 0.57, and 0 and 1 stay as they are.
#define RUMBLE_CURVE 0.8f

enum { MOTOR_LEFT, MOTOR_RIGHT, MOTOR_COUNT };

typedef struct {
    int motors;   // 0 = not looked at yet, -1 = the controller can't rumble, 1 = one motor, 2 = left and right handle
    CHHapticEngine *engines[MOTOR_COUNT];   // the engines playing now (nil = that motor is off)
    float playing[MOTOR_COUNT];   // the strength each motor plays now, 0-1
    CFAbsoluteTime changed_at;   // when the strengths last changed
} PadRumble;

static PadRumble pad_rumble[PAD_SLOTS];   // main thread only
static float pad_rumble_wanted[PAD_SLOTS][MOTOR_COUNT];   // guarded by pad_lock
static int pad_rumble_queued[PAD_SLOTS];   // guarded by pad_lock: an update for the slot is on its way

static int rumble_switched_off(void) {
    const char *mode = getenv("RT_HAPTICS");
    return mode && !strcmp(mode, "off");
}

// Main thread: how the slot's controller can rumble. Both handles (Xbox, DualSense): one motor each; otherwise one
// engine for the whole controller.
static void rumble_look_at(int slot, GCController *controller) {
    PadRumble *rumble = &pad_rumble[slot];
    GCDeviceHaptics *haptics = controller.haptics;
    if (!haptics) {
        rumble->motors = -1;
        fprintf(stderr, "[pad] slot %d: this controller has no rumble\n", slot);
        return;
    }
    NSSet<GCHapticsLocality> *localities = haptics.supportedLocalities;
    int both_handles = [localities containsObject:GCHapticsLocalityLeftHandle] &&
                       [localities containsObject:GCHapticsLocalityRightHandle];
    rumble->motors = both_handles ? 2 : 1;
    fprintf(stderr, "[pad] slot %d: rumble through %s\n", slot,
            both_handles ? "two motors (left and right handle)" : "one motor");
}

// Main thread: release every engine of the slot, which stops all of its controller's haptics.
static void rumble_stop(int slot) {
    PadRumble *rumble = &pad_rumble[slot];
    @autoreleasepool {
        for (int m = 0; m < MOTOR_COUNT; m++) {
            [rumble->engines[m] stopWithCompletionHandler:nil];
            rumble->engines[m] = nil;
            rumble->playing[m] = 0;
        }
    }
}

// One continuous event at `level`, an hour long: it lasts until the slot's engines are released.
static NSData *rumble_pattern(float level) {
    NSString *ahap = [NSString
        stringWithFormat:@"{\"Version\":1.0,\"Pattern\":[{\"Event\":{\"Time\":0.0,\"EventType\":\"HapticContinuous\","
                         @"\"EventDuration\":3600.0,\"EventParameters\":[{\"ParameterID\":\"HapticIntensity\","
                         @"\"ParameterValue\":%.3f}]}}]}",
                         level];
    return [ahap dataUsingEncoding:NSUTF8StringEncoding];
}

// Main thread: a new engine for one part of the controller, playing `level`. nil if it couldn't.
static CHHapticEngine *motor_play(GCController *controller, GCHapticsLocality locality, float level) {
    CHHapticEngine *engine = [controller.haptics createEngineWithLocality:locality];
    if (!engine)
        return nil;
    engine.playsHapticsOnly = YES;
    engine.autoShutdownEnabled = NO;
    NSError *error = nil;
    if (![engine startAndReturnError:&error] || ![engine playPatternFromData:rumble_pattern(level) error:&error]) {
        static int reported;
        if (!reported++)
            fprintf(stderr, "[pad] rumble did not start: %s\n", error.localizedDescription.UTF8String ?: "?");
        [engine stopWithCompletionHandler:nil];
        return nil;
    }
    return engine;
}

// Main thread: play the given strengths on the slot's controller, from nothing playing.
static void rumble_play(int slot, GCController *controller, const float targets[MOTOR_COUNT]) {
    PadRumble *rumble = &pad_rumble[slot];
    @autoreleasepool {
        if (rumble->motors == 2) {
            GCHapticsLocality handles[MOTOR_COUNT] = { GCHapticsLocalityLeftHandle, GCHapticsLocalityRightHandle };
            for (int m = 0; m < MOTOR_COUNT; m++) {
                if (targets[m] > 0)
                    rumble->engines[m] = motor_play(controller, handles[m], targets[m]);
            }
        } else if (targets[MOTOR_LEFT] > 0) {
            rumble->engines[MOTOR_LEFT] = motor_play(controller, GCHapticsLocalityDefault, targets[MOTOR_LEFT]);
        }
        for (int m = 0; m < MOTOR_COUNT; m++)
            rumble->playing[m] = rumble->engines[m] ? targets[m] : 0;
    }
}

// Main thread: take the game's latest request for the slot, so that the next change sends a new update.
static void rumble_take_request(int slot, float *left, float *right) {
    os_unfair_lock_lock(&pad_lock);
    *left = pad_rumble_wanted[slot][MOTOR_LEFT];
    *right = pad_rumble_wanted[slot][MOTOR_RIGHT];
    pad_rumble_queued[slot] = 0;
    os_unfair_lock_unlock(&pad_lock);
}

// Main thread: the strengths the slot's motors should play for a request. One motor plays the stronger of the two.
static void rumble_targets(int slot, float left, float right, float out[MOTOR_COUNT]) {
    if (pad_rumble[slot].motors == 2) {
        out[MOTOR_LEFT] = left;
        out[MOTOR_RIGHT] = right;
    } else {
        out[MOTOR_LEFT] = left > right ? left : right;
        out[MOTOR_RIGHT] = 0;
    }
    for (int m = 0; m < MOTOR_COUNT; m++) {
        if (out[m] > 0)
            out[m] = powf(out[m], RUMBLE_CURVE);
    }
}

// Main thread: how long to wait before `targets` may replace what the slot plays; 0 = now, -1 = not worth a change.
static double rumble_wait(int slot, const float targets[MOTOR_COUNT]) {
    const PadRumble *rumble = &pad_rumble[slot];
    float biggest_step = 0;
    for (int m = 0; m < MOTOR_COUNT; m++) {
        int was_running = rumble->playing[m] > 0;
        int will_run = targets[m] > 0;
        if (was_running != will_run)
            return 0;   // a motor starts or stops: always at once
        float step = fabsf(targets[m] - rumble->playing[m]);
        if (step > biggest_step)
            biggest_step = step;
    }
    if (biggest_step < RUMBLE_MIN_STEP)
        return -1;
    double since = CFAbsoluteTimeGetCurrent() - rumble->changed_at;
    return since >= RUMBLE_MIN_INTERVAL ? 0 : RUMBLE_MIN_INTERVAL - since;
}

static void rumble_apply(int slot);
// Main thread: look at the slot again after `seconds`, for a change that came too soon after the last one.
static void rumble_apply_later(int slot, double seconds) {
    os_unfair_lock_lock(&pad_lock);
    int already = pad_rumble_queued[slot];
    pad_rumble_queued[slot] = 1;
    os_unfair_lock_unlock(&pad_lock);
    if (already)
        return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        rumble_apply(slot);
    });
}

// Main thread: bring the slot's motors to the game's latest request.
static void rumble_apply(int slot) {
    float left;
    float right;
    rumble_take_request(slot, &left, &right);
    GCController *controller = pad_controller[slot];
    if (!controller)
        return;
    if (pad_rumble[slot].motors == 0)
        rumble_look_at(slot, controller);
    if (pad_rumble[slot].motors < 0)
        return;
    float targets[MOTOR_COUNT];
    rumble_targets(slot, left, right, targets);
    double wait = rumble_wait(slot, targets);
    if (wait > 0) {
        rumble_apply_later(slot, wait);
        return;
    }
    if (wait < 0)
        return;
    @try {
        rumble_stop(slot);
        rumble_play(slot, controller, targets);
    } @catch (NSException *exception) {
        fprintf(stderr, "[pad] slot %d: rumble failed: %s\n", slot, exception.reason.UTF8String ?: "?");
    }
    pad_rumble[slot].changed_at = CFAbsoluteTimeGetCurrent();
}

// Main thread: the controller in the slot is going away.
static void rumble_release(int slot) {
    rumble_stop(slot);
    pad_rumble[slot].motors = 0;
}

// Any thread: the game's XInputSetState. Returns 1 if a controller is in the slot, as XInput does.
int host_pad_rumble(int index, float low, float high) {
    pad_start();
    int here = host_pad_read(index, NULL);
    if (!here || !rt32_game.pad_rumble || rumble_switched_off())
        return here;
    os_unfair_lock_lock(&pad_lock);
    int changed = pad_rumble_wanted[index][MOTOR_LEFT] != low || pad_rumble_wanted[index][MOTOR_RIGHT] != high;
    pad_rumble_wanted[index][MOTOR_LEFT] = low;
    pad_rumble_wanted[index][MOTOR_RIGHT] = high;
    int send = changed && !pad_rumble_queued[index];
    if (send)
        pad_rumble_queued[index] = 1;
    os_unfair_lock_unlock(&pad_lock);
    if (send) {
        dispatch_async(dispatch_get_main_queue(), ^{
            rumble_apply(index);
        });
    }
    return here;
}
