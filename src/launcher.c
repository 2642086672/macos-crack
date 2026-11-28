#include <stdlib.h>
#include <unistd.h>
#include <string.h>
#include <libgen.h>
#include <stdio.h>
/* 用法: launcher <dylib> <real-binary> [args...] */
int main(int argc, char **argv) {
    if (argc < 3) return 1;
    const char *dylib = argv[1];
    const char *real  = argv[2];
    setenv("DYLD_INSERT_LIBRARIES", dylib, 1);
    /* 用剩余参数 exec，argv[0] 保持真实路径 */
    char **nargv = &argv[2];
    nargv[0] = (char *)real;
    execv(real, nargv);
    perror("execv");
    return 1;
}
