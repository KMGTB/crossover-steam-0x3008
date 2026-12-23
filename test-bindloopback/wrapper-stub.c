/*
 * wrapper-stub.c - tiny fake wineserver.real used by run-tests.sh to observe
 * what environment ops/wineserver-wrapper hands to the real binary.
 * It only prints the handful of variables the wrapper is supposed to set;
 * it never opens a socket and never runs Wine.
 */
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    const char *v;
    int i;

    printf("stub argc=%d", argc - 1);
    for (i = 1; i < argc; i++) printf(" arg%d=%s", i, argv[i]);
    printf("\n");
    v = getenv("DYLD_INSERT_LIBRARIES");
    printf("DYLD_INSERT_LIBRARIES=%s\n", v ? v : "<unset>");
    v = getenv("CX_BINDFIX_LOG");
    printf("CX_BINDFIX_LOG=%s\n", v ? v : "<unset>");
    v = getenv("CX_BINDFIX_LOG_MAX_BYTES");
    printf("CX_BINDFIX_LOG_MAX_BYTES=%s\n", v ? v : "<unset>");
    return 0;
}
