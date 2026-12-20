// Update 20's items 1 to 4 (pen/briefs/BRIEF-WATCH-UPDATE-20.md), on the host, beside logic_test.cpp:
//   g++ -std=c++17 -I src -I .pio/libdeps/twatchs3_sx1262/ArduinoJson/src test/u20_test.cpp -o /tmp/u20 && /tmp/u20
// Red first: -DBASE keeps only the asserts written in update 19's names, so the file builds against update 19's headers
// and fails there by assertion (items 1 to 3); -DONLY=<n> runs one item. Item 4 has no update 19 names: on 19 it fails
// to build.
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <string>
#include "web4_logic.h"
#include "web4_pipe.h"
#include "web4_store.h"
#include "web4_sync.h"
#include "web4_talk.h"

#ifndef ONLY
#define ONLY 0
#endif
#define ITEM(n) (ONLY == 0 || ONLY == (n))

static Web4Store st, st2;  // big: kept off the stack

static bool parse(const std::string &j, Web4Store &d, Web4SyncMeta &m) { return web4SyncParse(j.c_str(), j.size(), d, m); }

// A SYNC with one card that needs him, then the conversation newest first: his CEO's answer and the turn it answers.
static const char *CONV_SYNC =
    "{\"waiting\":5,\"cards\":["
    "{\"handle\":\"evt_1\",\"kind\":\"A question\",\"from\":\"Your CEO\",\"when\":\"2 min ago\",\"title\":\"Land it?\",\"text\":\"t\","
    "\"answer\":\"here\",\"yes\":\"Yes\",\"no\":\"No\"},"
    "{\"handle\":\"answer-7\",\"kind\":\"An answer\",\"from\":\"Your CEO\",\"when\":\"9:41\",\"title\":\"9:41 The bank is booked\","
    "\"text\":\"The bank is booked for ten.\",\"answer\":\"here\",\"yes\":\"Got it\"},"
    "{\"handle\":\"said-6\",\"kind\":\"You said\",\"from\":\"You\",\"when\":\"9:40\",\"title\":\"9:40 Book the bank\","
    "\"text\":\"Book the bank for Monday.\",\"answer\":\"here\"},"
    "{\"handle\":\"answer-5\",\"kind\":\"An answer\",\"from\":\"Your CEO\",\"when\":\"Fri 18 Dec 17:02\",\"title\":\"17:02 Done\","
    "\"text\":\"Done.\",\"answer\":\"here\",\"yes\":\"Got it\"}"
    "],\"line\":{\"n\":7,\"text\":\"The bank is booked for ten.\"}}";

int main()
{
    char line[100];

    // ---------- item 1: a talk holds through a gap and goes on ----------
    if (ITEM(1)) {
        TalkRules r;
        r.begin(1000);
        assert(r.check(1000, false, 80, false) == TALK_GO);                  // the link dropped: hold, never a stop
        assert(r.check(1000 + 3000, true, 80, false) == TALK_GO);            // 3 s with no frame accepted: hold
        assert(r.check(1000 + 119000, false, 80, false) == TALK_GO);         // still inside the 2 minutes
        assert(r.check(1000 + 119000, true, 80, false) == TALK_GO);
#ifndef BASE
        assert(r.holding(1000, false) && r.holding(4000, true) && !r.holding(3999, true));
        assert(r.check(1000 + TALK_HOLD_MS, false, 80, false) == TALK_STOP_LINK);  // 2 minutes out of reach: it ends
        TalkRules g;
        g.begin(0);
        assert(g.check(TALK_HOLD_MS - 1, true, 80, false) == TALK_GO && g.check(TALK_HOLD_MS, true, 80, false) == TALK_STOP_GAVE_UP);
        // a hold, then the phone takes sound again: the same talk goes on, the time held is kept for the record
        TalkRules h;
        h.begin(0);
        h.onAccepted(1000);
        assert(h.check(50000, false, 80, false) == TALK_GO && h.heldUpTo(50000, false) == 0 + 49000);
        h.onAccepted(60000);
        assert(h.heldMs == 59000 && !h.holding(60001, true) && h.check(60000 + TALK_HOLD_MS - 1, true, 80, false) != TALK_STOP_LINK);
        h.onAccepted(60060);  // a frame 60 ms later is not a hold
        assert(h.heldMs == 59000);
        // the quiet clock stands still while the watch holds (else a hold could end the talk as "quiet")
        TalkRules q;
        q.begin(0);
        for (uint32_t now = 0; now <= 500000; now += 1000) q.onAccepted(now);
        for (uint32_t now = 500000; now <= 619000; now += 1000) assert(q.check(now, false, 80, false) == TALK_GO);
        q.onAccepted(619000);
        assert(q.check(619001, true, 80, false) == TALK_GO);
        // ... and so does the door's 30 s wait: no "Web4 not reached" while the phone cannot even take sound
        TalkRules d;
        d.begin(0);
        TalkState t = {};
        t.state = TALK_PHONE_LIVE;
        t.heard = 3;
        t.sent = 1;
        d.onTalk(t, 1000);
        for (uint32_t now = 1000; now < 100000; now += 1000) assert(d.check(now, false, 80, false) == TALK_GO);
        // the ring holds 2 minutes (126 s) of sound in PSRAM, in order, at every MTU
        static uint8_t rb[TALK_RING_BYTES];
        TalkRing ring;
        ring.begin(rb, sizeof(rb), 3);
        assert(TALK_RING_BYTES == 386400 && ring.cap == 2100 && web4TalkSeconds(ring.cap, 3) == 126);
        uint8_t f[TALK_SLOT], out[1 + TALK_SLOT];
        memset(f, 0x55, sizeof(f));
        for (uint32_t i = 0; i < 2000; i++) {  // 120 s held: nothing dropped
            f[0] = (uint8_t)i, f[1] = (uint8_t)(i >> 8);
            ring.push(f, TALK_SLOT);
        }
        assert(ring.count == 2000 && ring.droppedTotal == 0 && web4TalkSeconds(ring.count, 3) == 120);
        assert(ring.peek(out, sizeof(out)) == 1 + TALK_SLOT && out[0] == 0 && out[1] == 0 && out[2] == 0);  // the oldest first
        ring.pop();
        assert(ring.peek(out, sizeof(out)) && out[1] == 1);
        for (uint32_t i = 0; i < 200; i++) ring.push(f, TALK_SLOT);  // past 126 s the oldest goes, counted
        assert(ring.count == 2100 && ring.droppedTotal == 99 && ring.peek(out, sizeof(out)) && out[0] == 99);
        ring.wipe();
        bool zero = true;
        for (size_t i = 0; i < sizeof(rb); i++) zero = zero && rb[i] == 0;
        assert(zero && !ring.count);
        TalkRing r1;  // a small MTU (1 packet a frame): the same bytes still hold about 2 minutes
        r1.begin(rb, sizeof(rb), 1);
        assert(r1.cap == 6232 && web4TalkSeconds(r1.cap, 1) >= 120);
        // held sound drains at twice real time after a ~2 s burst; normal flow (a frame every 60 ms) is never held back
        TalkPace p;
        p.begin(10000);
        int burst = 0;
        while (p.may(10000)) p.sent(10000, 3), burst++;
        assert(burst == 34);
        int n = burst;
        for (uint32_t now = 10001; now <= 70000; now++)
            while (p.may(now)) p.sent(now, 3), n++;
        assert(n >= 2030 && n <= 2036);  // 60 s of link: 2,000 frames, 120 s of sound
        TalkPace flow;
        flow.begin(0);
        for (uint32_t now = 0; now < 600000; now += 60) {
            assert(flow.may(now));
            flow.sent(now, 3);
        }
        // the OPEN: today's app reads target and format; the talk's number and "resume" let a new app go on in the same talk
        uint8_t op[16];
        assert(web4TalkOpenPayload(op, sizeof(op), TALK_FORMAT_OPUS, 0x12345678u, true, 42) == TALK_OPEN_LEN);
        const uint8_t want[] = {4, 1, 0x12, 0x34, 0x56, 0x78, 1, 0, 42};
        assert(!memcmp(op, want, sizeof(want)) && web4TalkOpenPayload(op, 8, 1, 1, false, 0) == 0);
        assert(web4TalkOpenPayload(op, sizeof(op), 1, 7, false, 70000) == 9 && op[6] == 0 && op[7] == 0xFF && op[8] == 0xFF);
        // the phone lost the stream (CLOSE 3): a gap, open again; its own stops still end the talk
        assert(web4TalkClosedWhy(PIPE_CLOSE_PROTOCOL, false, 50, 0) == TALK_GO);
        assert(web4TalkClosedWhy(PIPE_CLOSE_PROTOCOL, true, 50, 0) == TALK_STOP_PHONE);
        assert(web4TalkClosedWhy(PIPE_CLOSE_NORMAL, false, 50, 0) == TALK_STOP_PHONE_CLOSED);
        // what the bar says while holding and while the held sound drains
        TalkRules b;
        b.begin(0);
        assert(web4TalkBarWords(b, 1000, "w", false, 12, line, sizeof(line)) && !strcmp(line, "Holding: phone out of reach. 12 s held"));
        assert(web4TalkBarWords(b, 4000, "w", true, 4, line, sizeof(line)) && !strcmp(line, "Holding: phone not taking sound. 4 s held"));
        b.onAccepted(5000);
        assert(web4TalkBarWords(b, 5000, "w", true, 40, line, sizeof(line)) && !strcmp(line, "Sending held sound: 40 s"));
        assert(!web4TalkBarWords(b, 5000, "w", true, 1, line, sizeof(line)) && !strcmp(line, "w"));
#endif
        puts("u20 item 1 passed");
    }

    // ---------- item 2: why a talk ended, exactly ----------
    if (ITEM(2)) {
        TalkRules r;
        r.begin(0);
        TalkState t = {};
        t.state = TALK_PHONE_LIVE;
        t.heard = 3;
        t.sent = 1;
        r.onTalk(t, 1000);
        r.onAccepted(31000);
        assert(web4TalkCloseReason(r.check(31001, true, 80, false)) == 8);  // Web4 not reached: its own reason (was 6)
#ifndef BASE
        assert(r.check(31001, true, 80, false) == TALK_STOP_DOOR);
        // each cause its own CLOSE reason (the watch's own stops) or none (the phone's, the link's)
        assert(web4TalkCloseReason(TALK_STOP_PRESSED) == 0 && web4TalkCloseReason(TALK_STOP_QUIET) == 4);
        assert(web4TalkCloseReason(TALK_STOP_CAP) == 5 && web4TalkCloseReason(TALK_STOP_GAVE_UP) == 6);
        assert(web4TalkCloseReason(TALK_STOP_BATTERY) == 7 && web4TalkCloseReason(TALK_STOP_DOOR) == 8);
        assert(web4TalkCloseReason(TALK_STOP_LINK) == -1 && web4TalkCloseReason(TALK_STOP_PHONE) == -1);
        // the stop screen in plain words, with the sound that never went
        TalkRules z;
        z.begin(0);
        web4TalkStopLine(TALK_STOP_PRESSED, z, true, "", 0, line, sizeof(line));
        assert(!line[0]);  // his press with nothing lost: no line, as before
        web4TalkStopLine(TALK_STOP_PRESSED, z, false, "", 4, line, sizeof(line));
        assert(!strcmp(line, "Ended. 4 s not sent."));
        web4TalkStopLine(TALK_STOP_LINK, z, false, "", 95, line, sizeof(line));
        assert(!strcmp(line, "Stopped: phone out of reach for 2 minutes. 95 s not sent."));
        web4TalkStopLine(TALK_STOP_GAVE_UP, z, true, "", 120, line, sizeof(line));
        assert(!strcmp(line, "Stopped: your phone took no sound for 2 minutes. Open Web4 Relay. 120 s not sent."));
        web4TalkStopLine(TALK_STOP_DOOR, r, true, "", 0, line, sizeof(line));
        assert(!strcmp(line, "Stopped: Web4 not reached. 2 phrases waiting."));
        web4TalkStopLine(TALK_STOP_QUIET, z, true, "", 0, line, sizeof(line));
        assert(!strcmp(line, "Stopped: quiet for 10 minutes"));
        web4TalkStopLine(TALK_STOP_BATTERY, z, true, "", 0, line, sizeof(line));
        assert(!strcmp(line, "Stopped: battery low"));
        TalkRules ph;
        ph.begin(0);
        t.state = TALK_PHONE_STOP;
        t.why = 13;
        t.text[0] = 0;
        ph.onTalk(t, 10);
        web4TalkStopLine(TALK_STOP_PHONE, ph, true, "", 0, line, sizeof(line));
        assert(!strcmp(line, "Stopped: a newer talk took over"));
        assert(!strcmp(web4TalkPhoneLine(14), "Stopped: your phone put Web4 Relay to sleep"));
        assert(!strcmp(web4TalkPhoneLine(11), "Words wait on your phone until Web4 is ready"));
        for (uint8_t w = 1; w <= 14; w++) assert(web4TalkPhoneLine(w) && strlen(web4TalkPhoneLine(w)) < 80);
        // the last 8 ends, newest first, for the phone after every SYNC
        TalkLog log = {};
        for (uint8_t i = 0; i < 9; i++) {
            TalkEnd e = {};
            e.cause = i == 8 ? TALK_STOP_LINK : TALK_STOP_PRESSED;
            e.phoneWhy = i;
            e.seconds = (uint16_t)(100 + i);
            e.heldS = (uint16_t)(i == 8 ? 121 : 0);
            e.unsentS = (uint16_t)(i == 8 ? 95 : 0);
            e.at = 1766190000u + i;
            log.add(e);
        }
        assert(log.n == 8 && log.e[0].cause == TALK_STOP_LINK && log.e[0].unsentS == 95 && log.e[7].phoneWhy == 1);
        uint8_t fr[PIPE_HDR + 2 + TALK_LOG_N * 12];
        size_t n = web4PipeTalkLog(fr, sizeof(fr), 0x0102, log, web4PipeMaxPayload(185));
        assert(n == PIPE_HDR + 2 + 8 * 12 && fr[0] == 0xFF && fr[1] == PIPE_TALKLOG && fr[2] == 1 && fr[3] == 2);
        assert(fr[4] == 1 && fr[5] == 8 && fr[6] == TALK_STOP_LINK && fr[7] == 8 && fr[8] == 0 && fr[9] == 108);
        assert(fr[10] == 0 && fr[11] == 121 && fr[12] == 0 && fr[13] == 95);
        uint32_t at = (uint32_t)fr[14] << 24 | fr[15] << 16 | fr[16] << 8 | fr[17];
        assert(at == 1766190008u);
        assert(web4PipeTalkLog(fr, sizeof(fr), 1, log, 43) == PIPE_HDR + 2 + 3 * 12 && fr[5] == 3);  // a small MTU: the newest that fit
        assert(web4PipeTalkLog(fr, sizeof(fr), 1, log, 1) == 0);
        TalkLog bad = {};
        bad.n = 200;  // a damaged record from NVS is cut, never overrun
        bad.add(TalkEnd{});
        assert(bad.n == 8 && web4PipeTalkLog(fr, sizeof(fr), 1, bad, 240) == PIPE_HDR + 2 + 8 * 12);
#endif
        puts("u20 item 2 passed");
    }

    // ---------- item 3: the conversation has a page of its own ----------
    if (ITEM(3)) {
        Web4SyncMeta m;
        Web4Seen seen;
        bool lineNew = false;
        memset(&seen, 0, sizeof(seen));
        assert(parse("{\"waiting\":1,\"cards\":[{\"handle\":\"evt_1\",\"kind\":\"A question\",\"answer\":\"here\"}]}", st, m));
        web4SyncBuzz(seen, st, m, true, lineNew);
        // a new answer is news (one short), not "needs you" (two short); his own words buzz nothing
        assert(parse("{\"waiting\":1,\"cards\":[{\"handle\":\"evt_1\",\"kind\":\"A question\",\"answer\":\"here\"},"
                     "{\"handle\":\"answer-7\",\"kind\":\"An answer\",\"answer\":\"here\",\"yes\":\"Got it\"}]}", st, m));
        assert(web4SyncBuzz(seen, st, m, false, lineNew) == WEB4_BUZZ_KNOW);
        assert(parse("{\"waiting\":1,\"cards\":[{\"handle\":\"said-8\",\"kind\":\"You said\",\"answer\":\"here\"}]}", st, m));
        assert(web4SyncBuzz(seen, st, m, false, lineNew) == WEB4_BUZZ_NONE);
        assert(parse("{\"waiting\":2,\"cards\":[{\"handle\":\"evt_2\",\"kind\":\"A choice\",\"answer\":\"here\"}]}", st, m));
        assert(web4SyncBuzz(seen, st, m, false, lineNew) == WEB4_BUZZ_YOU);  // a card that needs him: two short, as before
        // 3 that need him and the conversation's 20 all ride (update 19 cut the list at 10)
        std::string j = "{\"waiting\":3,\"cards\":[";
        for (int i = 0; i < 23; i++)
            j += std::string(i ? "," : "") + "{\"handle\":\"" + (i < 3 ? "evt_" : "answer-") + std::to_string(i) + "\",\"kind\":\"" +
                 (i < 3 ? "A question" : "An answer") + "\",\"answer\":\"here\",\"title\":\"t\",\"text\":\"x\"}";
        j += "]}";
        assert(parse(j, st, m) && st.nCards == 23);
#ifndef BASE
        assert(web4NeedsShown(st) == 3 && web4ConvShown(st) == 20 && web4WaitingShown(st) == 3);
        assert(parse(CONV_SYNC, st, m) && st.nCards == 4);
        assert(st.cards[0].conv == WEB4_CONV_NO && st.cards[1].conv == WEB4_CONV_ANSWER && st.cards[2].conv == WEB4_CONV_SAID);
        assert(!strcmp(st.cards[1].yes, "Got it") && st.cards[1].watchAnswerable && !strcmp(st.cards[1].when, "9:41"));
        assert(!strcmp(st.cards[3].when, "Fri 18 Dec 17:02") && !strcmp(st.cards[2].body, "Book the bank for Monday."));
        // Needs you: its header counts 1 and its footer "+4 more on your phone" (waiting 5): answers counted in neither
        assert(web4NeedsShown(st) == 1 && web4ConvShown(st) == 3 && web4WaitingShown(st) == 5);
        assert(web4ShowsAsNeeds(st, st.cards[0]) && !web4ShowsAsNeeds(st, st.cards[1]) && web4ShowsAsConv(st, st.cards[2]));
        // a card with no kind (an older server) is a card that needs him, as update 19 drew it
        assert(parse("{\"cards\":[{\"handle\":\"x\"}]}", st2, m) && st2.cards[0].conv == WEB4_CONV_NO);
#endif
        puts("u20 item 3 passed");
    }

    // ---------- item 4: a cleared or answered card leaves the screen at once ----------
#ifndef BASE
    if (ITEM(4)) {
        Web4SyncMeta m;
        assert(parse(CONV_SYNC, st, m));
        st.nHidden = 0;
        // Got it on the answer: it and the turn it answers leave at once; the older answer and the card that needs him stay
        web4StoreHide(st, "answer-7", 1000);
        assert(web4CardHidden(st, st.cards[1]) && web4CardHidden(st, st.cards[2]) && !web4CardHidden(st, st.cards[3]));
        assert(web4ConvShown(st) == 1 && web4NeedsShown(st) == 1 && web4WaitingShown(st) == 5);
        // a late SYNC that still lists them (sent before the press landed) does not bring them back
        assert(parse(CONV_SYNC, st2, m));
        memcpy(st.cards, st2.cards, sizeof(st.cards));
        web4HiddenPrune(st, 2000);
        assert(web4ConvShown(st) == 1 && st.nHidden == 2);
        // the send failed (undo, no link, refused, no answer): both come back
        web4StoreUnhide(st, "answer-7");
        assert(web4ConvShown(st) == 3 && st.nHidden == 0);
        // Approve on a card that needs him: off Needs you and its count at once
        web4StoreHide(st, "evt_1", 3000);
        assert(web4NeedsShown(st) == 0 && web4WaitingShown(st) == 4 && web4ConvShown(st) == 3);
        // the server's next SYNC no longer lists it: the entry goes; listed past 10 minutes: the server is believed
        std::string without = std::string(CONV_SYNC);
        without.replace(without.find("\"handle\":\"evt_1\""), 16, "\"handle\":\"evt_9\"");
        assert(parse(without, st2, m));
        memcpy(st.cards, st2.cards, sizeof(st.cards));
        web4HiddenPrune(st, 4000);
        assert(st.nHidden == 0 && web4NeedsShown(st) == 1);
        web4StoreHide(st, "answer-5", 5000);
        web4HiddenPrune(st, 5000 + WEB4_HIDDEN_MS - 1);
        assert(st.nHidden == 1);
        web4HiddenPrune(st, 5000 + WEB4_HIDDEN_MS);
        assert(st.nHidden == 0);
        // pressed twice: one entry; never more than 16 (the oldest goes)
        web4StoreHide(st, "answer-5", 6000);
        web4StoreHide(st, "answer-5", 6001);
        assert(st.nHidden == 1);
        for (int i = 0; i < 20; i++) web4StoreHide(st, ("gone-" + std::to_string(i)).c_str(), 7000);
        assert(st.nHidden == WEB4_HIDDEN_MAX && !web4CardHidden(st, st.cards[3]));
        web4StoreHide(st, "", 1);  // no handle: nothing
        web4StoreUnhide(st, nullptr);
        puts("u20 item 4 passed");
    }
#endif

    puts("u20_test: all passed");
    return 0;
}
