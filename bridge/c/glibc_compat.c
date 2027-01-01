// glibc >= 2.38 headers redirect strtol/sscanf to __isoc23_* symbols when C
// code (here: aws-lc, pulled in by Temporal Core's TLS stack) is built on a
// recent distribution. Lean links executables against its own, older glibc
// sysroot, which lacks those symbols. Plain C11 wrappers bridge the gap; the
// behavior differences (C23 binary literals) do not matter for aws-lc.
//
// Compiled with -std=c11 and without _GNU_SOURCE, so the calls below are not
// themselves redirected.

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

long __isoc23_strtol(const char *nptr, char **endptr, int base) {
  return strtol(nptr, endptr, base);
}

int __isoc23_sscanf(const char *str, const char *format, ...) {
  va_list ap;
  va_start(ap, format);
  int r = vsscanf(str, format, ap);
  va_end(ap);
  return r;
}
