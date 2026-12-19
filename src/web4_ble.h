// Bluetooth for the watch: the pipe service (PIPE.md) and the iPhone's notification feed (ANCS) on one link.
#pragma once
#include <Arduino.h>

void bleBegin();
void bleLoop();                 // call from loop(): all Bluetooth work after the radio's callbacks happens here
bool blePairPending();          // six digits are on the screen, waiting for the side button
void bleConfirm(bool yes);      // the side button said yes (or the 30 s ran out)
bool bleLinkHeld();             // connected and encrypted
bool bleAlive();                // advertising or connected: part of "healthy" for the update rollback
void bleForget();               // delete every bond and drop the link
String bleText();               // for the Phone page
void bleSelfTest();             // one SELFTEST line

// Called by bleLoop, defined in main.cpp.
void web4OnPairPrompt(uint32_t pin);  // 0 when the prompt is over
void web4OnNotification(const char *app, const char *title, const char *line, bool buzz);
