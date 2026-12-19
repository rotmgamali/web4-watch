// The fake backend: fills the store with made-up lines so every screen can be seen and pressed.
// Nothing here is real work, a real company or a real person. Nothing leaves the watch.
// v1a's pipe replaces this whole file (same three functions, see web4_store.h).
#include <stdio.h>
#include "web4_store.h"

Web4Store web4Store;

static const char *DEMO_WORDS[] = {"Ask", "the", "team", "to", "finish", "the", "quarterly", "report", "by",
                                   "Friday", "and", "send", "me", "the", "draft."};
static const int DEMO_WORD_COUNT = sizeof(DEMO_WORDS) / sizeof(DEMO_WORDS[0]);
static const uint32_t DEMO_NOTICE_AT_MS = 45000;  // one phone notification after boot, to feel the buzz

static bool listening = false;
static int wordsShown = 0;
static uint32_t nextWordMs = 0, replyAtMs = 0, startedMs = 0, lastNowMs = 0;
static bool noticeDone = false;
static char replyText[96];

static void addCard(const char *id, const char *who, const char *when, const char *title, const char *body,
                    const char *yes, const char *no, bool phoneOnly, const char *r0, const char *r1, const char *r2)
{
    if (web4Store.nCards >= WEB4_MAX_CARDS) return;
    Web4Card &c = web4Store.cards[web4Store.nCards++];
    web4Copy(c.id, id);
    web4Copy(c.who, who);
    web4Copy(c.when, when);
    web4Copy(c.title, title);
    web4Copy(c.body, body);
    web4Copy(c.yes, yes);
    web4Copy(c.no, no);
    c.phoneOnly = phoneOnly;
    web4Copy(c.replies[0], r0);
    web4Copy(c.replies[1], r1);
    web4Copy(c.replies[2], r2);
}

static void addNow(const char *title, const char *state, Web4Tone tone, const char *body)
{
    if (web4Store.nNow >= WEB4_MAX_NOW) return;
    Web4Now &n = web4Store.now[web4Store.nNow];
    snprintf(n.id, sizeof(n.id), "n%u", (unsigned)web4Store.nNow);
    web4Store.nNow++;
    web4Copy(n.title, title);
    web4Copy(n.state, state);
    n.tone = tone;
    web4Copy(n.body, body);
}

static void addPrompt(const char *text, const char *hint)
{
    if (web4Store.nPrompts >= WEB4_MAX_PROMPTS) return;
    Web4Prompt &p = web4Store.prompts[web4Store.nPrompts++];
    web4Copy(p.text, text);
    web4Copy(p.hint, hint);
}

static void setLine(const char *from, const char *text, Web4Buzz buzz)
{
    web4Copy(web4Store.line.from, from);
    web4Copy(web4Store.line.text, text);
    web4Store.line.buzz = buzz;
    web4Store.line.seq++;
}

void web4BackendBegin()
{
    web4Store.demo = true;
    web4Store.conn = WEB4_LINKED;
    addCard("c1", "Finance", "9:02 am", "Approve the March invoice run?",
            "What it is. 42 invoices drafted from the March time records, each total checked against the hours.\n\n"
            "Checked. A second agent read every line and found nothing to change.\n\n"
            "If you say yes. They go to your outbox as drafts for one last look. Nothing is sent today.\n\n"
            "The way back. Every draft can be deleted in one step.",
            "Approve", "Decline", false, "Yes, go ahead", "Wait until Monday", "What could go wrong?");
    addCard("c2", "Ops", "10:15 am", "Move the weekly review to Thursday?",
            "Two of the four people are out on Wednesday. Thursday at 10 am is free for everyone.",
            "Move it", "Keep it", false, "Thursday is fine", "Make it Friday", "Who is out?");
    addCard("c3", "Finance", "11:40 am", "A payment to approve",
            "A supplier payment is ready. Money is approved on your phone, never on the watch.",
            "", "", true, "", "", "");
    addNow("March invoices", "needs you", WEB4_TONE_YOU,
           "42 drafts are ready and checked. They wait for your yes on the card in Needs you.");
    addNow("Website refresh", "building", WEB4_TONE_WORK,
           "The new front page is being built. A preview link comes to your phone when it is ready.");
    addNow("Inbox tidy-up", "running", WEB4_TONE_WORK,
           "Old newsletters are being filed. Nothing is deleted; everything goes to one folder.");
    addNow("Quarterly report", "queued", WEB4_TONE_WAIT,
           "Starts when the invoice run is done. A first draft by Friday.");
    addPrompt("Approve the invoice run", "its checks are green");
    addPrompt("What is running now?", "always here");
    addPrompt("Send me today's summary", "ready at 5 pm");
    addPrompt("Pause all new work", "stops new jobs, not running ones");
    setLine("Your OS agent", "The March invoices are checked. Your yes sends them to drafts.", WEB4_BUZZ_NONE);
    web4Touch();
}

static void removeCard(const char *id)
{
    for (int i = 0; i < web4Store.nCards; i++) {
        if (strcmp(web4Store.cards[i].id, id) != 0) continue;
        for (int j = i; j + 1 < web4Store.nCards; j++) web4Store.cards[j] = web4Store.cards[j + 1];
        web4Store.nCards--;
        return;
    }
}

void web4BackendLoop(uint32_t nowMs)
{
    if (!startedMs) startedMs = nowMs ? nowMs : 1;
    lastNowMs = nowMs;
    if (listening && wordsShown < DEMO_WORD_COUNT && (int32_t)(nowMs - nextWordMs) >= 0) {
        size_t len = strlen(web4Store.heard);
        snprintf(web4Store.heard + len, sizeof(web4Store.heard) - len, "%s%s", len ? " " : "", DEMO_WORDS[wordsShown++]);
        nextWordMs = nowMs + 450;
        web4Touch();
    }
    if (replyAtMs && (int32_t)(nowMs - replyAtMs) >= 0) {
        replyAtMs = 0;
        setLine("Your OS agent", replyText, WEB4_BUZZ_KNOW);
        web4Touch();
    }
    if (!noticeDone && nowMs - startedMs > DEMO_NOTICE_AT_MS) {
        noticeDone = true;
        setLine("Calendar", "Team call in 10 minutes.", WEB4_BUZZ_KNOW);
        web4Touch();
    }
}

static void replyLater(const char *text)
{
    web4Copy(replyText, text);
    replyAtMs = (lastNowMs + 2500) | 1;  // the OS agent answers a moment later; never 0 (0 = none)
}

void web4Emit(const Web4Action &a)
{
    char log[200];
    snprintf(log, sizeof(log), "ACTION kind=%u id=%s text=%s", (unsigned)a.kind, a.id ? a.id : "", a.text ? a.text : "");
    web4HwLog(log);
    switch (a.kind) {
    case WEB4_ACT_CARD_ANSWER:
        removeCard(a.id ? a.id : "");
        replyLater("Done. Your answer is with the team.");
        break;
    case WEB4_ACT_CARD_PHONE:
        replyLater("The card is on your phone now.");
        break;
    case WEB4_ACT_PROMPT:
    case WEB4_ACT_SAY:
        replyLater("Got it. On it now.");
        break;
    case WEB4_ACT_RECORD_START:  // demo: no microphone is opened; made-up words appear one by one
        listening = true;
        wordsShown = 0;
        web4Store.heard[0] = 0;
        break;
    case WEB4_ACT_RECORD_STOP:
        listening = false;
        break;
    case WEB4_ACT_RECORD_CANCEL:
        listening = false;
        web4Store.heard[0] = 0;
        break;
    }
    web4Touch();
}
