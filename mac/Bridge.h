#include <stdint.h>
#include <stdbool.h>
bool st_probe(void);
void st_reset(void);
void st_end(void);
uint64_t st_ms(void);
void st_redact(uint64_t);
void st_add(const char *, bool, uint64_t);
char * _Nonnull st_rows(const char *);
void st_free(char * _Nonnull);
#include <transcribe.h>
#include <transcribe/vad.h>
uint64_t st_begin(uint64_t);
void st_finish(uint64_t, const char * _Nonnull);
bool st_history_open(const char * _Nonnull, const uint8_t * _Nonnull, bool);
char * _Nullable st_history(const char * _Nonnull);
char * _Nullable st_pair_demo(const char * _Nonnull);
char * _Nullable st_grant_shared(const char * _Nonnull);
void st_revoke_agent(void);
char * _Nullable st_mail_demo(const char * _Nonnull);
