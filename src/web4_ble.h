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
void bleForget();               // delete every bond and drop the link
bool bleQuiet();                // for an update's download: Bluetooth off and its memory freed until restart; false if NimBLE was kept
int bleBonds();                 // phones bonded to this watch
void bleWake();                 // after a light sleep: advertise again
String bleText();               // for the Watch screen
void bleSelfTest();             // one SELFTEST line

// Called by bleLoop, defined in main.cpp.
void web4OnPairPrompt(uint32_t pin);  // 0 when the prompt is over
// (the notification and the pipe's ACK and LINE go to the backend: web4_store.h)
