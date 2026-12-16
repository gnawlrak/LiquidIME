#ifndef LIQUID_RIME_BRIDGE_H
#define LIQUID_RIME_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char *text;
    char *comment;
} LiquidRimeCandidate;

typedef struct {
    char *preedit;
    int cursor_pos;
    int sel_start;
    int sel_end;
    int page_size;
    int page_no;
    int is_last_page;
    int highlighted;
    int num_candidates;
    LiquidRimeCandidate *candidates;
    char *commit_preview;
    int is_ascii_mode;
    int is_composing;
} LiquidRimeContext;

typedef struct {
    char *schema_id;
    char *name;
} LiquidRimeSchema;

typedef struct {
    size_t size;
    LiquidRimeSchema *list;
} LiquidRimeSchemaList;

typedef void (*LiquidRimeNotificationHandler)(void *context_object,
                                              uintptr_t session_id,
                                              const char *message_type,
                                              const char *message_value);

bool liquid_rime_load(const char *library_path);
bool liquid_rime_load_plugin(const char *library_path);
bool liquid_rime_init(const char *shared_dir,
                      const char *user_dir,
                      const char *prebuilt_dir,
                      const char *log_dir);
bool liquid_rime_start_maintenance(void);
bool liquid_rime_is_maintenance(void);
void liquid_rime_join_maintenance(void);
void liquid_rime_finalize(void);
const char *liquid_rime_version(void);
void liquid_rime_set_notification_handler(LiquidRimeNotificationHandler handler,
                                          void *context_object);

uintptr_t liquid_rime_create_session(void);
bool liquid_rime_select_schema(uintptr_t session_id, const char *schema_id);
bool liquid_rime_get_schema_list(LiquidRimeSchemaList *out);
void liquid_rime_free_schema_list(LiquidRimeSchemaList *list);
bool liquid_rime_get_current_schema(uintptr_t session_id, char *buffer, size_t buffer_size);
void liquid_rime_destroy_session(uintptr_t session_id);
bool liquid_rime_process_key(uintptr_t session_id, int keycode, int mask);
bool liquid_rime_get_commit(uintptr_t session_id, char **commit);
void liquid_rime_free_commit(char *commit);
bool liquid_rime_get_context(uintptr_t session_id, LiquidRimeContext *context);
void liquid_rime_free_context(LiquidRimeContext *context);
bool liquid_rime_select_candidate(uintptr_t session_id, int index);
bool liquid_rime_change_page(uintptr_t session_id, bool backward);
bool liquid_rime_set_option(uintptr_t session_id, const char *option, bool value);
bool liquid_rime_get_option(uintptr_t session_id, const char *option);
const char *liquid_rime_get_input(uintptr_t session_id);
int liquid_rime_get_caret_pos(uintptr_t session_id);
void liquid_rime_set_caret_pos(uintptr_t session_id, int caret_pos);
void liquid_rime_clear_composition(uintptr_t session_id);

#ifdef __cplusplus
}
#endif

#endif
