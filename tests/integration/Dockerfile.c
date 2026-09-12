# A C dev image: the compiler, plus a header that exists **only in the image**.
#
# `gcc:14` already has the toolchain, so the only reason this Dockerfile
# exists is that header. Without it the suite has no image-only dependency to
# navigate into, and the out-of-mount shim is never exercised: a system header
# like `/usr/include/stdio.h` is present on any Linux host, so `BufNewFile`
# never fires there and Neovim simply opens the host's copy. That is what CI
# caught — the test passed on macOS, where /usr/include does not exist, and
# tested nothing on Linux.
#
# Header-only on purpose: clangd resolves and navigates headers, and needs no
# object code to do it. /usr/local/include is on gcc's default search path, so
# the fixture needs no -I.
FROM gcc:14

RUN mkdir -p /usr/local/include/riftdep && \
    printf '%s\n' \
      '#ifndef RIFTDEP_H' \
      '#define RIFTDEP_H' \
      '' \
      '/* Lives only inside the image. Navigating here from the project is' \
      '   what proves the server is reading the container, and the fetched' \
      '   buffer is what proves the out-of-mount shim ran. */' \
      'static inline int riftdep_answer(void) {' \
      '  return 42;' \
      '}' \
      '' \
      '#endif' \
      > /usr/local/include/riftdep/riftdep.h
