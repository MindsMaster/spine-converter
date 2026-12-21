#pragma once

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/** Frame layout mirrored by oracle/compare.zig and oracle/csharp/Output.cs */
static unsigned char *frame;
static size_t frame_size;
static size_t frame_capacity;

static void putBytes(const void *bytes, size_t size) {
    if (frame_size + size > frame_capacity) {
        frame_capacity = (frame_size + size) * 2;
        frame = (unsigned char *)realloc(frame, frame_capacity);
    }
    if (size) memcpy(frame + frame_size, bytes, size);
    frame_size += size;
}

static void putInt(int value) {
    putBytes(&value, sizeof(value));
}

static void putFloat(float value) {
    putBytes(&value, sizeof(value));
}

static void putText(const char *value) {
    int length = value ? (int)strlen(value) : 0;
    putInt(length);
    putBytes(value, length);
}

static void putFloats(const float *values, int count) {
    putInt(count);
    putBytes(values, count * sizeof(float));
}

static void putNull(void) {
    putInt(-1);
}

static void putNoSequence(void) {
    putInt(INT_MIN);
}

static void endFrame(void) {
    int size = (int)frame_size;
    fwrite(&size, sizeof(size), 1, stdout);
    fwrite(frame, 1, frame_size, stdout);
    frame_size = 0;
}
