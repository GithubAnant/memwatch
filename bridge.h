#include <stdbool.h>
#include <stdint.h>
char *mw_sample(bool full, const char *database);
void mw_free(char *json);
bool mw_valid(int32_t pid, uint64_t start);
uint64_t mw_cancel(void);
int64_t mw_size(const char *path);
bool mw_scan(const char *path, uint64_t token, void (*send)(char *, uint64_t));
bool mw_refresh_restricted(void);
