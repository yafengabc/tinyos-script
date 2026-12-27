#include <stdio.h>
#include <stdlib.h>

int main(void) {
    printf("before exit\n");
    exit(23);
    printf("after exit\n");
    return 99;
}
