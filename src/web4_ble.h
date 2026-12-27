// Bluetooth for the watch: the pipe service (PIPE.md) and the iPhone's notification feed (ANCS) on one link.
#pragma once
#include <Arduino.h>
#include "web4_store.h"

void bleBegin();
void bleLoop();                 // call from loop(): all Bluetooth work after the radio's callbacks happens here
bool blePairPending();          // six digits are on the screen, waiting for the side button
void bleConfirm(bool yes);      // the side button said yes (or the 30 s ran out)
bool bleLinkHeld();             // connected, encrypted, authenticated (digits confirmed) and bonded
bool bleAlive();                // advertising or connected: part of "healthy" for the update rollback
void bleForget();               // delete every bond and the app's key, and drop the link; the lines say what was left
void bleKeyOpen();              // update 25: he pressed "Allow a phone": an app may ask for its key for 2 minutes
bool bleKeyPress(bool allow);    // update 25: his answer to "Let this phone control itself?"; false: Allow, but the key could not be kept
bool bleQuiet();                // for an update's download: Bluetooth off and its memory freed until restart; false if NimBLE was kept
bool bleWorking();              // a glide, typing, a held key or a burst is going out: full speed
uint32_t bleDueMs();            // how long the loop may sleep before Bluetooth needs it (at most 5 s)
void bleLowPower(bool on);      // battery under 5%: no pointer movement (a release still goes)
String bleText();               // for the Watch screen
void bleSelfTest();             // one SELFTEST line
void bleHidSelfTest();          // update 21: the SELFTEST hid line
void bleHidSerial(const char *hex);  // update 21: "hid <hex>" on serial, a whole HID frame (PIPE.md "Update 21")
void bleBattery(int pct);       // the HID battery level, 0 to 100 (anything else is ignored)
bool bleHidKey(uint16_t usage); // fix round 1: one consumer key to the linked phone now (0x1AE: its on-screen keyboard); false: not sent
bool bleHidOn();                // the phone keyboard and pointer are on (NVS web4hid "off", read at start)
void bleHidSetOn(bool on);      // saved for the next start (it survives a restart); the caller restarts the watch

// Live talk's stream (PIPE.md "Target 4"), used by web4_talk.cpp. Sound goes only on the held (bonded) link.
uint16_t bleMtu();
bool bleTalkOpen(const uint8_t *p, size_t n); // OPEN on stream 1 with this payload (web4TalkOpenPayload); false: nothing went
bool bleTalkStreamOpen();                     // the talk's stream is open (false after a link drop or the phone's CLOSE)
bool bleTalkSend(const uint8_t *p, size_t n);  // one DATA (lost + packets), spends a credit; false: nothing sent or spent
uint16_t bleTalkCredit();
void bleTalkClose(uint8_t reason);            // the watch ends the talk (PIPE.md CLOSE reasons 0, 4, 5, 6, 7, 8)
bool bleSendView(uint8_t page, uint8_t row, const char *id);  // VIEW = 12
struct TalkState;
void web4OnTalk(const TalkState &t);          // TALK = 11 from the phone (web4_talk.cpp)
void web4OnTalkClosed(uint8_t reason);        // the phone sent CLOSE on the talk stream (web4_talk.cpp)

// From any task, defined in main.cpp: Bluetooth has news, so a sleeping loop runs now.
void web4WakeLoop();
// Called by bleLoop, defined in main.cpp.
void web4OnPairPrompt(uint32_t pin);  // 0 when the prompt is over
void web4OnKeyAsk(bool on, uint32_t number);  // update 25: an app asks to control the phone (its six digits); false: the question is over
// (the notification and the pipe's ACK and LINE go to the backend: web4_store.h)
