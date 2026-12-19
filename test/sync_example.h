// watch_sync's example answer from the watch door's contract, made up, minified
// as the phone forwards it (one word changed: the line says "Your team has it."). Used by test/logic_test.cpp and the pictures (host/render.cpp).
#pragma once
static const char *WEB4_SYNC_EXAMPLE =
    "{\"waiting\":3,\"cards\":["
    "{\"handle\":\"evt_7f3a91c2\",\"kind\":\"Your team asks\",\"from\":\"Your CEO\",\"when\":\"12 min ago\","
    "\"title\":\"Land the new chat page tonight?\",\"text\":\"The new chat page is built and checked. If you say yes it goes live "
    "tonight. The old page comes back with one switch.\",\"more\":false,\"answer\":\"here\",\"yes\":\"Yes, land it now\","
    "\"no\":\"Wait until morning\"},"
    "{\"handle\":\"evt_1b2c3d4e\",\"kind\":\"A choice\",\"from\":\"Your CEO\",\"when\":\"1 h ago\",\"title\":\"Which day for the call?\","
    "\"text\":\"Pick a day for the call with the bank.\",\"more\":false,\"answer\":\"here\",\"options\":[\"Monday\",\"Tuesday\",\"Thursday\"]},"
    "{\"handle\":\"evt_9e8d7c6b\",\"kind\":\"Your team asks\",\"from\":\"Your CEO\",\"when\":\"yesterday\",\"title\":\"Send the renewal mail?\","
    "\"text\":\"A mail to a customer is ready. Approve this on your phone.\",\"more\":false,\"answer\":\"phone\"}"
    "],\"now\":["
    "{\"title\":\"Fix the watch pairing page\",\"state\":\"working\"},"
    "{\"title\":\"Write the weekly summary\",\"state\":\"waiting\"},"
    "{\"title\":\"Land the new chat page\",\"state\":\"needs you\",\"card\":\"evt_7f3a91c2\"}"
    "],\"prompts\":["
    "{\"label\":\"Where are we?\",\"hint\":\"Everything in one line\",\"text\":\"Where are we on everything?\"},"
    "{\"label\":\"Land it\",\"hint\":\"The chat page waits on you\",\"text\":\"Yes, land the new chat page tonight.\"}"
    "],\"line\":{\"n\":4182,\"text\":\"Your team has it. The chat page lands tonight at 2 am your time.\",\"more\":false},"
    "\"zone\":\"America/Denver\",\"nextPollSec\":300}";
