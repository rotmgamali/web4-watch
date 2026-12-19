// The one seam between the watch's screens and whatever feeds them.
// The screens (web4_ui.cpp) only READ web4Store and only EMIT web4Emit().
// A backend fills the store and receives the actions: web4_backend.cpp (v1c), fed by the Bluetooth pipe
// and the iPhone's notifications through the link functions below. The made-up rows of web4_fake.cpp
// appear only after the serial command "demo on" (the screens then say "demo").
//
// Rules for any writer:
//   - text is plain ASCII (the watch's font has no curly quotes, dashes or accents);
//   - copy text in with web4Copy() so it is always cut and terminated;
//   - after any change, call web4Touch() so the screens redraw.
// main.cpp writes only the device part (clock, battery). No sound is ever in the store.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define WEB4_MAX_CARDS 8
#define WEB4_MAX_NOW 8
#define WEB4_MAX_PROMPTS 6
#define WEB4_MAX_REPLIES 3

enum Web4Conn : uint8_t {
    WEB4_LINKED = 0,  // the OS agent can be reached
    WEB4_NO_LINK,     // no Wi-Fi and no phone: "No connection"
    WEB4_NO_APP,      // phone bonded but its relay app does not answer
};

enum Web4Tone : uint8_t {  // the dot beside a Now row
    WEB4_TONE_WORK = 0,    // green: in work
    WEB4_TONE_YOU,         // gold: needs you
    WEB4_TONE_WAIT,        // grey: queued or waiting
};

enum Web4Buzz : uint8_t {
    WEB4_BUZZ_NONE = 0,
    WEB4_BUZZ_KNOW,  // one short: something to know
    WEB4_BUZZ_YOU,   // two short: it needs you
    WEB4_BUZZ_DOWN,  // one long: something is down
};

struct Web4Card {          // one card that waits on him
    char id[24];           // never shown
    char who[32];          // who asks, e.g. "Your OS agent", "Finance"
    char when[16];         // "9:02 pm"
    char title[96];
    char body[1200];       // the whole card; paragraphs split by a blank line
    char yes[16];          // the card's own button words, e.g. "Approve"
    char no[16];           // e.g. "Decline"
    bool watchAnswerable;  // opt-in: only true shows the card's buttons; false (the default, a zeroed card)
                           // is phone only: "Open on phone", no buttons, no voice answer
    char replies[WEB4_MAX_REPLIES][64];  // likely replies, written by the OS agent for this card
};

struct Web4Now {           // one piece of work in flight
    char id[24];
    char title[48];
    char state[16];        // one word: "testing", "building", "queued"
    Web4Tone tone;
    char body[600];        // its full card, read on tap
};

struct Web4Prompt {        // the menu the OS agent keeps, most likely first
    char text[64];         // sent word for word when tapped
    char hint[48];         // why it is here, e.g. "its tests are green"
};

struct Web4Line {          // the newest line: a phone notification or the OS agent
    uint32_t seq;          // bump to show it (the screens buzz and open it once per seq)
    char from[24];
    char text[240];
    Web4Buzz buzz;
};

// Phone only unless the data says the watch may answer and gives both button words.
inline bool web4CardPhoneOnly(const Web4Card &c) { return !c.watchAnswerable || !c.yes[0] || !c.no[0]; }

struct Web4Result {        // the phone's answer to one send: bumped once per send, in order
    uint32_t seq;
    uint8_t kind;          // the Web4ActKind that was sent
    bool ok;               // true only when the phone acknowledged delivery
};

struct Web4Store {
    // filled by the backend
    Web4Card cards[WEB4_MAX_CARDS];
    uint8_t nCards;
    Web4Now now[WEB4_MAX_NOW];
    uint8_t nNow;
    Web4Prompt prompts[WEB4_MAX_PROMPTS];
    uint8_t nPrompts;
    Web4Line line;
    Web4Conn conn;
    char heard[512];       // words heard so far while listening (live), then the final words
    bool demo;             // true while the fake fills the store: the screens say "demo"
    Web4Result result;     // "Sent" is shown only from here, never on the tap
    // filled by main.cpp
    char clock[8];         // "9:41", or "--:--" when the clock is not set
    char date[32];         // "Friday 18 December"
    int8_t battery;        // percent, -1 no battery (the power chip reads none)
    bool charging;
    char sys[480];         // the Watch screen: version, Bluetooth, Wi-Fi, updates (main.cpp)
    // bumped by web4Touch() on every change
    uint32_t version;
};

extern Web4Store web4Store;

inline void web4Touch() { web4Store.version++; }

// Copy with a cut: never overflows, always terminated.
template <size_t N> inline void web4Copy(char (&dst)[N], const char *src)
{
    size_t n = src ? strlen(src) : 0;
    if (n > N - 1) n = N - 1;
    memcpy(dst, src ? src : "", n);
    dst[n] = 0;
}

// What the screens send. Every action goes to the OS agent through the backend.
enum Web4ActKind : uint8_t {  // numbers are on the wire too (PIPE.md ACT kind)
    WEB4_ACT_CARD_ANSWER = 1,  // id = card, text = the button's words (card.yes or card.no)
    WEB4_ACT_CARD_PHONE,       // id = card: put this card on his phone
    WEB4_ACT_PROMPT,           // text = the prompt, word for word
    WEB4_ACT_RECORD_START,     // id = the card being read, or "" (start listening)
    WEB4_ACT_RECORD_STOP,      // stop listening; the backend finishes web4Store.heard
    WEB4_ACT_RECORD_CANCEL,    // drop what was heard, send nothing
    WEB4_ACT_SAY,              // text = words he confirmed; id = the card they answer, or ""
};

struct Web4Action {
    Web4ActKind kind;
    const char *id;
    const char *text;
};

// Provided by main.cpp (the watch) or host/render.cpp (pictures): one line to the serial log.
void web4HwLog(const char *line);

// The backend: these three, in one file.
void web4BackendBegin();                  // fill the store once
void web4BackendLoop(uint32_t nowMs);     // called every loop; may change the store
void web4Emit(const Web4Action &action);  // an action from the screens

// The link (web4_ble.cpp on the watch, host/render.cpp for the pictures).
Web4Conn web4LinkConn();  // no bonded link: NO_LINK; linked but the Web4 Relay app does not answer: NO_APP
bool web4LinkSendAct(uint16_t seq, uint8_t kind, const char *id, const char *text);  // false: nothing went
// ... and what the link hands the backend (web4_backend.cpp):
void web4OnAck(uint16_t seq, uint8_t result);                                         // PIPE.md ACK
void web4OnLine(uint8_t buzz, const char *from, const char *text);                    // PIPE.md LINE (UTF-8)
void web4OnNotification(const char *app, const char *title, const char *line, Web4Buzz buzz);  // ANCS (UTF-8)
void web4DemoSet(bool on);  // serial "demo on" / "demo off"

// The made-up rows (web4_fake.cpp), used by the backend only while demo is on.
void web4DemoBegin();
void web4DemoLoop(uint32_t nowMs);
void web4DemoEmit(const Web4Action &action);
