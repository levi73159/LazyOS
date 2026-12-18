// hello.c
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int add(int a, int b);
int mul(int a, int b);

int main() {
    char buf[256];
    printf("Enter your name: ");
    fflush(stdout);
    fgets(buf, sizeof(buf), stdin);
    printf("Hello, %s", buf);

    printf("uid=%u euid=%u gid=%u egid=%u\n",
           (unsigned)getuid(), (unsigned)geteuid(),
           (unsigned)getgid(), (unsigned)getegid());

    if (getuid() == 0) {
        printf("I am root!\n");
        setgid(2000);
        setuid(1000); // drop privileges to user with uid 1000
        printf("uid=%u euid=%u gid=%u egid=%u\n",
               (unsigned)getuid(), (unsigned)geteuid(),
               (unsigned)getgid(), (unsigned)getegid());
    } else {
        printf("I am not root!\n");
    }


    FILE *f = fopen("/boot/test/test.msg", "r");
    if (f) {
        printf("opened test.msg\n");
        char buf[256];
        while (fgets(buf, sizeof(buf), f)) {
            printf("%s", buf);
        }
        fclose(f);
    } else {
        return -1;
    }

    printf("That crazy!, the filesystem is working for a change\n");
    printf("Yay or nay?\n");
    fgets(buf, sizeof(buf), stdin);
    if (tolower(buf[0]) == 'y') {
        printf("Im glad your happy!\n");
    } else {
        printf("GO FUCKING KILL YOURSELF\n");
    }

    printf("Lets do some math, give me two numbers\n");
    int a, b;

    scanf("%d %d", &a, &b);
    printf("The sum of %d and %d is %d\n", a, b, add(a, b));
    printf("The product of %d and %d is %d\n", a, b, mul(a, b));

    return 0;
}
