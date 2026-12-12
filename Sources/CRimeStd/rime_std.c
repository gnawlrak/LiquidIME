#include "rime_api_stdbool.h"
#include "key_table.h"

#include <dlfcn.h>

const void *liquid_rime_std_api(void) {
    void *symbol = dlsym(RTLD_DEFAULT, "rime_get_api_stdbool");
    if (!symbol) {
        return NULL;
    }
    RimeApi_stdbool *(*get_api)(void) = (RimeApi_stdbool * (*)(void)) symbol;
    return get_api();
}
