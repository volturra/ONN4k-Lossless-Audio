#include "dtshd_passthrough.h"

int __android_log_print(int p, const char *t, const char *f, ...)
{
    (void)p;
    (void)t;
    (void)f;
    return 0;
}
