#include <stdio.h>

#include <riftdep/riftdep.h>

#include "util.h"

int main(void) {
  /* `riftdep.h` exists only in the image, never on the host: resolving it is
     what proves clangd is reading the container, and `gd` onto it is what
     exercises the out-of-mount shim. */
  printf("%d\n", add(2, riftdep_answer()));

  /* Planted on purpose: the suite asserts clangd reports it. */
  int wrong = "not an int";
  return wrong;
}
