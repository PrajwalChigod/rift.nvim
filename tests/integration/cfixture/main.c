#include <stdio.h>

#include <riftdep/riftdep.h>

#include "util.h"

/* Defined only by the `-D` in compile_commands.json, never by clangd's
   fallback flags. Without it the suite cannot tell whether clangd read the
   database: the planted error below is reported either way, because inferred
   flags are enough to type-check this file. Measured 2026-09-12 against
   clangd 22.1.6. */
#ifndef RIFT_FROM_COMPILE_COMMANDS
#error "rift: clangd did not take its flags from compile_commands.json"
#endif

int main(void) {
  /* `riftdep.h` exists only in the image, never on the host: resolving it is
     what proves clangd is reading the container, and `gd` onto it is what
     exercises the out-of-mount shim. */
  printf("%d\n", add(2, riftdep_answer()));

  /* `size_t` is defined by clang's builtin headers, which live beside the
     clangd binary in rift's `/opt/rift` mount and nowhere else: `gd` onto
     it exercises a file only the tooling container can see. */
  size_t width = sizeof(int);
  (void)width;

  /* Planted on purpose: the suite asserts clangd reports it. */
  int wrong = "not an int";
  return wrong;
}
