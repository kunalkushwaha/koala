/* S02A1: the C fuzz driver's oracle self-test. Accepts koala-transfer's
   `receive` arguments and reads stdin; input starting with '!' overflows a heap
   buffer (ASan), '?' overflows a signed integer (UBSan), '~' never exits,
   '^' writes outside the destination. Anything else exits 0. */
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
  char input[64] = {0};
  ssize_t n = read(STDIN_FILENO, input, sizeof input - 1);
  if (n <= 0 || argc < 9) return 0;
  if (input[0] == '!') {
    char *volatile buffer = malloc(8);
    memset(buffer, 'x', 16); /* read back, so the store is not optimized away */
    printf("%c\n", buffer[12]);
    free(buffer);
  } else if (input[0] == '?') {
    volatile int value = INT_MAX;
    value += (int)n;
    printf("%d\n", value);
  } else if (input[0] == '~') {
    for (;;) sleep(1);
  } else if (input[0] == '^') {
    char path[4096];
    snprintf(path, sizeof path, "%s", argv[2]);
    char *slash = strrchr(path, '/');
    if (slash) *slash = 0; /* DEST's parent exists; DEST does not yet */
    strncat(path, "/../escaped", sizeof path - strlen(path) - 1);
    FILE *f = fopen(path, "w");
    if (f) fclose(f);
  }
  return 0;
}
