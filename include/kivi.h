#ifndef KIVI_H
#define KIVI_H
#include <stddef.h>

typedef struct kivi kivi;

enum {
  KIVI_OK = 0,
  KIVI_NOT_FOUND = 1,
  KIVI_INVALID = -1,
  KIVI_CORRUPTED = -2,
  KIVI_TOO_LARGE = -3,
  KIVI_NO_MEMORY = -4,
  KIVI_IO = -5
};

int kivi_open(const char *path, kivi **out);
void kivi_close(kivi *db);
int kivi_put(kivi *db, const void *key, size_t key_len, const void *val,
             size_t val_len);
int kivi_get(kivi *db, const void *key, size_t key_len, unsigned char **out,
             size_t *out_len);
int kivi_del(kivi *db, const void *key, size_t key_len);
void kivi_free(unsigned char *ptr, size_t len);
#endif
