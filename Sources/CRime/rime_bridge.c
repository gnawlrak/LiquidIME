#include "rime_bridge.h"
#include "rime_api.h"

#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

static void *g_rime_handle = NULL;
static RimeApi *g_api = NULL;

bool liquid_rime_load(const char *library_path) {
    if (g_api) {
        return true;
    }
    g_rime_handle = dlopen(library_path, RTLD_NOW | RTLD_GLOBAL);
    if (!g_rime_handle) {
        return false;
    }
    void *symbol = dlsym(g_rime_handle, "rime_get_api");
    if (!symbol) {
        return false;
    }
    RimeApi *(*get_api)(void) = (RimeApi * (*)(void)) symbol;
    g_api = get_api();
    return g_api != NULL;
}

bool liquid_rime_load_plugin(const char *library_path) {
    return dlopen(library_path, RTLD_NOW | RTLD_GLOBAL) != NULL;
}

bool liquid_rime_init(const char *shared_dir,
                      const char *user_dir,
                      const char *prebuilt_dir,
                      const char *log_dir) {
    if (!g_api) {
        return false;
    }
    RIME_STRUCT(RimeTraits, traits);
    traits.shared_data_dir = shared_dir;
    traits.user_data_dir = user_dir;
    traits.prebuilt_data_dir = prebuilt_dir;
    traits.log_dir = log_dir;
    traits.distribution_name = "Liquid";
    traits.distribution_code_name = "liquid";
    traits.distribution_version = "0.1.0";
    traits.app_name = "rime.liquid";
    traits.min_log_level = 1;
    static const char *modules[] = {"default", "lua", "octagram", "predict", NULL};
    traits.modules = modules;
    g_api->setup(&traits);
    g_api->initialize(&traits);
    return true;
}

bool liquid_rime_start_maintenance(void) {
    return g_api && g_api->start_maintenance(True);
}

bool liquid_rime_is_maintenance(void) {
    return g_api && g_api->is_maintenance_mode();
}

void liquid_rime_join_maintenance(void) {
    if (g_api) {
        g_api->join_maintenance_thread();
    }
}

void liquid_rime_finalize(void) {
    if (g_api) {
        g_api->finalize();
        g_api = NULL;
    }
}

const char *liquid_rime_version(void) {
    return g_api ? g_api->get_version() : NULL;
}

void liquid_rime_set_notification_handler(LiquidRimeNotificationHandler handler,
                                          void *context_object) {
    if (g_api) {
        g_api->set_notification_handler((RimeNotificationHandler) handler, context_object);
    }
}

uintptr_t liquid_rime_create_session(void) {
    return g_api ? (uintptr_t) g_api->create_session() : 0;
}

bool liquid_rime_select_schema(uintptr_t session_id, const char *schema_id) {
    return g_api && g_api->select_schema((RimeSessionId) session_id, schema_id);
}

bool liquid_rime_get_schema_list(LiquidRimeSchemaList *out) {
    if (!g_api || !out) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    RimeSchemaList list = {0};
    if (!g_api->get_schema_list(&list)) {
        return false;
    }
    out->size = list.size;
    if (list.size > 0) {
        out->list = calloc(list.size, sizeof(LiquidRimeSchema));
        for (size_t i = 0; i < list.size; i++) {
            const char *sid = list.list[i].schema_id;
            const char *sname = list.list[i].name;
            out->list[i].schema_id = strdup(sid ? sid : "");
            out->list[i].name = strdup(sname ? sname : (sid ? sid : ""));
        }
    }
    g_api->free_schema_list(&list);
    return true;
}

void liquid_rime_free_schema_list(LiquidRimeSchemaList *list) {
    if (!list) {
        return;
    }
    if (list->list) {
        for (size_t i = 0; i < list->size; i++) {
            free(list->list[i].schema_id);
            free(list->list[i].name);
        }
        free(list->list);
    }
    memset(list, 0, sizeof(*list));
}

bool liquid_rime_get_current_schema(uintptr_t session_id, char *buffer, size_t buffer_size) {
    if (!g_api || !buffer || buffer_size == 0) {
        return false;
    }
    return g_api->get_current_schema((RimeSessionId) session_id, buffer, buffer_size);
}

void liquid_rime_destroy_session(uintptr_t session_id) {
    if (g_api) {
        g_api->destroy_session((RimeSessionId) session_id);
    }
}

bool liquid_rime_process_key(uintptr_t session_id, int keycode, int mask) {
    return g_api && g_api->process_key((RimeSessionId) session_id, keycode, mask);
}

bool liquid_rime_get_commit(uintptr_t session_id, char **commit) {
    if (!g_api || !commit) {
        return false;
    }
    *commit = NULL;
    RIME_STRUCT(RimeCommit, rime_commit);
    if (!g_api->get_commit((RimeSessionId) session_id, &rime_commit)) {
        return false;
    }
    if (rime_commit.text) {
        *commit = strdup(rime_commit.text);
    }
    g_api->free_commit(&rime_commit);
    return *commit != NULL;
}

void liquid_rime_free_commit(char *commit) {
    free(commit);
}

bool liquid_rime_get_context(uintptr_t session_id, LiquidRimeContext *out) {
    if (!g_api || !out) {
        return false;
    }
    memset(out, 0, sizeof(*out));

    RIME_STRUCT(RimeContext, context);
    if (!g_api->get_context((RimeSessionId) session_id, &context)) {
        return false;
    }

    out->preedit = strdup(context.composition.preedit ? context.composition.preedit : "");
    out->cursor_pos = context.composition.cursor_pos;
    out->sel_start = context.composition.sel_start;
    out->sel_end = context.composition.sel_end;
    out->page_size = context.menu.page_size;
    out->page_no = context.menu.page_no;
    out->is_last_page = context.menu.is_last_page;
    out->highlighted = context.menu.highlighted_candidate_index;
    out->commit_preview = context.commit_text_preview ? strdup(context.commit_text_preview) : NULL;
    out->num_candidates = context.menu.num_candidates;

    if (out->num_candidates > 0) {
        out->candidates = calloc((size_t) out->num_candidates, sizeof(LiquidRimeCandidate));
        for (int i = 0; i < out->num_candidates; i++) {
            const char *text = context.menu.candidates[i].text;
            const char *comment = context.menu.candidates[i].comment;
            out->candidates[i].text = strdup(text ? text : "");
            out->candidates[i].comment = comment ? strdup(comment) : NULL;
        }
    }

    RIME_STRUCT(RimeStatus, status);
    if (g_api->get_status((RimeSessionId) session_id, &status)) {
        out->is_ascii_mode = status.is_ascii_mode;
        out->is_composing = status.is_composing;
        g_api->free_status(&status);
    }

    g_api->free_context(&context);
    return true;
}

void liquid_rime_free_context(LiquidRimeContext *context) {
    if (!context) {
        return;
    }
    free(context->preedit);
    free(context->commit_preview);
    if (context->candidates) {
        for (int i = 0; i < context->num_candidates; i++) {
            free(context->candidates[i].text);
            free(context->candidates[i].comment);
        }
        free(context->candidates);
    }
    memset(context, 0, sizeof(*context));
}

bool liquid_rime_select_candidate(uintptr_t session_id, int index) {
    return g_api && g_api->select_candidate_on_current_page((RimeSessionId) session_id, (size_t) index);
}

bool liquid_rime_change_page(uintptr_t session_id, bool backward) {
    return g_api && g_api->change_page((RimeSessionId) session_id, backward ? True : False);
}

bool liquid_rime_set_option(uintptr_t session_id, const char *option, bool value) {
    if (!g_api) {
        return false;
    }
    g_api->set_option((RimeSessionId) session_id, option, value ? True : False);
    return true;
}

bool liquid_rime_get_option(uintptr_t session_id, const char *option) {
    return g_api && g_api->get_option((RimeSessionId) session_id, option);
}

const char *liquid_rime_get_input(uintptr_t session_id) {
    return g_api ? g_api->get_input((RimeSessionId) session_id) : NULL;
}

int liquid_rime_get_caret_pos(uintptr_t session_id) {
    return g_api ? (int) g_api->get_caret_pos((RimeSessionId) session_id) : 0;
}

void liquid_rime_set_caret_pos(uintptr_t session_id, int caret_pos) {
    if (g_api) {
        g_api->set_caret_pos((RimeSessionId) session_id, (size_t) caret_pos);
    }
}

void liquid_rime_clear_composition(uintptr_t session_id) {
    if (g_api) {
        g_api->clear_composition((RimeSessionId) session_id);
    }
}
