// Update 30: what a crash restart leaves on the three wake pins, run on the framework's own esp32-hal-gpio.c (its
// pinMode and attachInterrupt) in the order the maker's start and sleepBegin() use them. Each boot is a fork: new RAM,
// the same pins. The restart loop of 28 December is the case with the line held; it must be there without
// web4PinsQuiet and gone with it.
#include "gpio_fakes.h"
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#include GPIO_C
#include "web4_pins.h"

void cleanupFunctional(void *arg) { (void)arg; }
Chip *chip;
static const uint8_t PINS[3] = {21, 16, 14};  // PMU_INT, TP_INT, SENSOR_INT (the maker's T-Watch S3)
static const char *NAMES[3] = {"button", "touch", "tilt"};
static int fired[3], wrong;

static void maker(void) {}
static void onWakePin(void *arg)  // as in main.cpp: off as it fires
{
    int i = (int)(intptr_t)arg - 1;
    gpio_intr_disable(PINS[i]);
    fired[i]++;
}
static int boot(bool quiet)  // 0: setup() ended; 5: the interrupt watchdog; 6: a held line was not heard once
{
    pid_t pid = fork();
    if (!pid) {
        if (quiet) web4PinsQuiet(PINS, 3);
        for (int i = 0; i < 3; i++) {  // initPMU, initTouch, initSensor
            pinMode(PINS[i], i == 2 ? INPUT : INPUT_PULLUP);
            attachInterrupt(PINS[i], maker, i == 2 ? RISING : FALLING);
        }
        for (int i = 0; i < 3; i++) attachInterruptArg(PINS[i], onWakePin, (void *)(intptr_t)(i + 1), i == 2 ? ONHIGH_WE : ONLOW_WE);
        for (int i = 0; i < 3; i++) if ((chip->high[PINS[i]] == (i == 2)) != (fired[i] > 0)) _Exit(6);
        _Exit(0);
    }
    int st = 0;
    waitpid(pid, &st, 0);
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}
static void lines(int held) { for (int i = 0; i < 3; i++) chip->high[PINS[i]] = (i == 2) == (i == held); }
static void want(int got, int must, const char *what, int i)
{
    printf("%s %s, %s held: ended with %d\n", got == must ? "ok   " : "WRONG", what, NAMES[i], got);
    if (got != must) wrong++;
}

int main(void)
{
    chip = mmap(NULL, sizeof(Chip), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    setvbuf(stdout, NULL, _IONBF, 0);
    for (int i = 0; i < 3; i++) {
        memset(chip, 0, sizeof(Chip));  // power on
        lines(i);
        want(boot(false), 0, "power on", i);
        lines(-1);
        boot(false);  // the watch runs, its pins at level
        lines(i);     // the line is held as it crashes
        want(boot(false), 5, "restart as before update 30", i);
        want(boot(false), 5, "and again", i);
        want(boot(true), 0, "restart with web4PinsQuiet", i);
        want(boot(true), 0, "and again", i);
    }
    return wrong ? 1 : (puts("gpio_test ok"), 0);
}
