/*
 * Reaching your own Monitor (ng-monitor on your computer) through the
 * relay, end to end encrypted. Every call blocks, so call it off the main
 * thread, and one at a time per handle. Strings returned are freed with
 * ownmonitor_free.
 */
#ifndef OWNMONITOR_H
#define OWNMONITOR_H
#include <stdint.h>

void ownmonitor_free(char *_Nullable text);
/* {"status":200,"body":…}, or {"status":…,"error":"…"} (status 0: not reached). */
char *_Nonnull ownmonitor_pair(const char *_Nonnull relay, const char *_Nonnull code, const char *_Nonnull phone);
void *_Nullable ownmonitor_open(const char *_Nonnull relay, const char *_Nonnull monitor, const char *_Nonnull monitor_key, const char *_Nonnull phone_key);
void ownmonitor_close(void *_Nullable tunnel);
/* Method HELLO: the Monitor's name and the key of its notifications. */
char *_Nonnull ownmonitor_call(void *_Nullable tunnel, const char *_Nonnull method, const char *_Nonnull path, const char *_Nullable body);
/* Events after `since` (-1: from now on). */
void *_Nullable ownmonitor_events(void *_Nullable tunnel, int64_t since);
/* A message; "": nothing yet; NULL: the connection is gone. */
char *_Nullable ownmonitor_next(void *_Nullable events);
void ownmonitor_events_close(void *_Nullable events);

/* A recording as an MP3; the WAV is deleted once it's complete. 0: it
 * couldn't be made, and the WAV stays. */
int32_t ttng_wav_to_mp3(const char *_Nonnull wav, const char *_Nonnull mp3);
#endif
