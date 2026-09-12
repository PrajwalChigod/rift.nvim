#include <stdio.h>

#include "util.h"

int main(void) {
  printf("%d\n", add(2, 3));

  /* Planted on purpose: the suite asserts clangd reports it. */
  int wrong = "not an int";
  return wrong;
}
