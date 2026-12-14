// SPDX-License-Identifier: GPL-2.0-or-later
//
// Reports whether macOS says media is playing: the state Control Center's
// play/pause shows. Writes "1" or "0" and a newline to stdout each time that
// state changes, then keeps running until stdin closes.
//
// WHY THIS RUNS INSIDE /usr/bin/perl: macOS answers MediaRemote's now-playing
// questions only for Apple-signed programs. Asked from Audiout's own process it
// replies "not playing" with an empty track (checked on macOS 27.0, 2026-12-13).
// /usr/bin/perl is Apple-signed and does not check the signature of libraries
// it loads, so NowPlayingMonitor.swift starts perl, has it load this library
// and call `audiout_now_playing_run`. The open-source mediaremote-adapter
// project reads the same state the same way.
//
// make-app.sh compiles this into Contents/Frameworks/libAudioutNowPlaying.dylib.

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

typedef void (*IsPlayingFn)(dispatch_queue_t, void (^)(Boolean));
typedef void (*RegisterFn)(dispatch_queue_t);

static IsPlayingFn isPlayingFn;
static int lastReported = -1;

static void report(void) {
    isPlayingFn(dispatch_get_main_queue(), ^(Boolean playing) {
        int now = playing ? 1 : 0;
        if (now == lastReported) return;
        lastReported = now;
        printf("%d\n", now);
        fflush(stdout);
    });
}

static void observe(void *handle, const char *symbol) {
    CFStringRef *name = (CFStringRef *)dlsym(handle, symbol);
    if (name == NULL || *name == NULL) return;
    [[NSNotificationCenter defaultCenter] addObserverForName:(__bridge NSString *)*name
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) { report(); }];
}

// Called by perl as an XSUB, so it receives perl's interpreter and CV
// arguments; it ignores both and never returns.
void audiout_now_playing_run(void *interpreter, void *cv) {
    void *handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    if (handle == NULL) exit(2);
    isPlayingFn = (IsPlayingFn)dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
    RegisterFn registerFn = (RegisterFn)dlsym(handle, "MRMediaRemoteRegisterForNowPlayingNotifications");
    if (isPlayingFn == NULL) exit(2);

    if (registerFn != NULL) registerFn(dispatch_get_main_queue());
    observe(handle, "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification");
    observe(handle, "kMRMediaRemoteNowPlayingApplicationDidChangeNotification");

    // razor: the notifications above are the fast path, but they are private and
    // unverified on every macOS version, so a one-second poll guarantees the
    // state is never more than a second stale. Drop the poll once the
    // notifications are confirmed live on the oldest supported macOS.
    dispatch_source_t poll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(poll, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(poll, ^{ report(); });
    dispatch_resume(poll);

    // Audiout holds our stdin open. When it quits or crashes, stdin closes and
    // this process ends with it instead of lingering.
    dispatch_source_t input = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(input, ^{
        char buffer[64];
        if (read(STDIN_FILENO, buffer, sizeof buffer) <= 0) exit(0);
    });
    dispatch_resume(input);

    // Must be a CFRunLoop, not dispatch_main(): once registered, MediaRemote
    // answers from a cache that only its run-loop-delivered updates refresh.
    // Under dispatch_main() every later answer repeated the first one
    // (macOS 27.0, 2026-12-13).
    CFRunLoopRun();
}
