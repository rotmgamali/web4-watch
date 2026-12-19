// Updates over Wi-Fi with rollback. The manifest address, its token and its certificate live in NVS
// (namespace web4ota), set only over the USB serial port: never in the source, the image or a log.
#pragma once
#include <Arduino.h>

void otaTlsToPsram();                          // first line of setup(): mbedTLS allocates from PSRAM from then on
void otaBlock(const char *why);                 // a reason no update may start (nullptr: none); set once at boot
void otaBegin();                                // at the start of setup(): rollback bookkeeping and the health deadline
void otaHealthy();                              // the screen is up and Bluetooth advertises: keep this image
void otaLoop(bool wifiJoined, bool onCharger);  // checks now and then; downloads, verifies, switches, restarts
void otaCommand(const String &args);            // serial: "url <u>", "token <t>", "ca <base64 pem>", "show", "check"
String otaText();                               // one line for the Power page
void otaSelfTest();

// Called by otaLoop while it downloads, defined in main.cpp: shows text on the screen and redraws.
void web4OnUpdating(const String &text);
