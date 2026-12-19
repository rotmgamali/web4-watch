// The pictures are drawn with the watch's own LVGL settings (src/lv_conf.h); only the allocator differs,
// because the watch's comes from the maker's library (PSRAM) and the build box has plain malloc.
#ifndef WEB4_HOST_LV_CONF_H
#define WEB4_HOST_LV_CONF_H
#include "../src/lv_conf.h"
#undef LV_USE_STDLIB_MALLOC
#define LV_USE_STDLIB_MALLOC LV_STDLIB_CLIB
#endif
