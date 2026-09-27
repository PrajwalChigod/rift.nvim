#include <stdio.h>

#include <riftdep/riftdep.h>

#include "util.h"

/* Per-file guard. main.c's own entry in the database defines RIFT_MAIN and
   never RIFT_UTIL; util.c's entry is the other way round. When clangd matches
   this file to its own entry it sees RIFT_MAIN and neither guard fires. When
   it falls back to inferred flags it copies a *different* entry's command --
   util.c's, the nearest -- so RIFT_UTIL appears and RIFT_MAIN does not, and
   one of these fires. A single shared macro could not tell the two apart:
   inferred flags carry it too. Measured 2026-09-12 against clangd 22.1.6. */
#ifndef RIFT_MAIN
#error "rift: clangd did not match main.c to its own database entry"
#endif
#ifdef RIFT_UTIL
#error "rift: clangd used another file's flags for main.c (inferred, not matched)"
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
