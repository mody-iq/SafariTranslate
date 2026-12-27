#ifndef XTS_TSDEMUX_H
#define XTS_TSDEMUX_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Minimal MPEG-TS audio extractor: pulls the first AAC (ADTS) or MP3 stream out of
// concatenated HLS segments and writes the raw elementary stream to a file.
typedef struct {
    int pmtPid;
    int audioPid;
    int audioType;
    int skip;
    uint8_t carry[188];
    int carryLen;
    FILE *out;
    unsigned long long bytesOut;
} XTSTS;

static inline void XTSTSInit(XTSTS *t, FILE *out) {
    memset(t, 0, sizeof(*t));
    t->pmtPid = -1;
    t->audioPid = -1;
    t->out = out;
}

static inline void XTSTSWrite(XTSTS *t, const uint8_t *p, int n) {
    if (n <= 0 || !t->out) return;
    fwrite(p, 1, (size_t)n, t->out);
    t->bytesOut += (unsigned long long)n;
}

static inline void XTSTSPacket(XTSTS *t, const uint8_t *p) {
    int pid = ((p[1] & 0x1F) << 8) | p[2];
    int pusi = (p[1] & 0x40) != 0;
    int afc = (p[3] >> 4) & 3;
    int idx = 4;
    if (afc & 2) idx += 1 + p[4];
    if (!(afc & 1) || idx >= 188) return;
    const uint8_t *pl = p + idx;
    int plen = 188 - idx;

    if (pid == 0 && t->pmtPid < 0 && pusi) {
        int ptr = pl[0];
        if (1 + ptr + 8 > plen) return;
        const uint8_t *sec = pl + 1 + ptr;
        if (sec[0] != 0x00) return;
        int slen = ((sec[1] & 0x0F) << 8) | sec[2];
        int end = 3 + slen - 4;
        if (end > plen - 1 - ptr) end = plen - 1 - ptr;
        for (int i = 8; i + 4 <= end; i += 4) {
            int prog = (sec[i] << 8) | sec[i + 1];
            int ppid = ((sec[i + 2] & 0x1F) << 8) | sec[i + 3];
            if (prog != 0) { t->pmtPid = ppid; break; }
        }
    } else if (pid == t->pmtPid && t->audioPid < 0 && pusi) {
        int ptr = pl[0];
        if (1 + ptr + 12 > plen) return;
        const uint8_t *sec = pl + 1 + ptr;
        if (sec[0] != 0x02) return;
        int slen = ((sec[1] & 0x0F) << 8) | sec[2];
        int pil = ((sec[10] & 0x0F) << 8) | sec[11];
        int i = 12 + pil;
        int end = 3 + slen - 4;
        if (end > plen - 1 - ptr) end = plen - 1 - ptr;
        int bestPid = -1, bestType = 0;
        while (i + 5 <= end) {
            int st = sec[i];
            int epid = ((sec[i + 1] & 0x1F) << 8) | sec[i + 2];
            int elen = ((sec[i + 3] & 0x0F) << 8) | sec[i + 4];
            if (st == 0x0F) { bestPid = epid; bestType = st; break; }
            if ((st == 0x03 || st == 0x04) && bestPid < 0) { bestPid = epid; bestType = st; }
            i += 5 + elen;
        }
        if (bestPid >= 0) { t->audioPid = bestPid; t->audioType = bestType; }
    } else if (t->audioPid >= 0 && pid == t->audioPid) {
        if (pusi) {
            t->skip = 0;
            if (plen < 9 || pl[0] != 0 || pl[1] != 0 || pl[2] != 1) return;
            int start = 9 + pl[8];
            if (start > plen) { t->skip = start - plen; return; }
            XTSTSWrite(t, pl + start, plen - start);
        } else if (t->skip > 0) {
            if (t->skip >= plen) { t->skip -= plen; return; }
            XTSTSWrite(t, pl + t->skip, plen - t->skip);
            t->skip = 0;
        } else {
            XTSTSWrite(t, pl, plen);
        }
    }
}

static inline void XTSTSFeed(XTSTS *t, const uint8_t *data, size_t len) {
    uint8_t *buf = (uint8_t *)malloc(len + (size_t)t->carryLen);
    if (!buf) return;
    memcpy(buf, t->carry, (size_t)t->carryLen);
    memcpy(buf + t->carryLen, data, len);
    size_t total = len + (size_t)t->carryLen;
    size_t p = 0;
    while (total - p >= 188) {
        if (buf[p] != 0x47) { p++; continue; }
        XTSTSPacket(t, buf + p);
        p += 188;
    }
    size_t rest = total - p;
    if (rest > 187) rest = 187;
    memcpy(t->carry, buf + (total - rest), rest);
    t->carryLen = (int)rest;
    free(buf);
}

#endif
