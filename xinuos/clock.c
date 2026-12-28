/* Copyright 2026 ABLECLOUD. Apache-2.0.
 * SVR5 i386 time bridge. No shell or command interpreter. */
struct tv { long sec, usec; };
extern int gettimeofday(struct tv *, void *);
extern int settimeofday(const struct tv *, void *);
extern void _exit(int);
__asm__(".global _start\n_start:\n pushl %esp\n call apply\n");
void apply(unsigned *stack) {
    struct tv now, target = {0,0};
    if (*stack != 2 || gettimeofday(&now,0)) _exit(1);
    const char *s = (const char *)stack[2];
    if (*s != '1' && *s != '2') _exit(2);
    for (int i=0; i<19; ++i) {
        int digit=s[i]-'0';
        if (digit<0 || digit>9) _exit(2);
        if (i<10) {
            if (target.sec>214748364 || (target.sec==214748364 && digit>7)) _exit(2);
            target.sec=target.sec*10+digit;
        } else if (i<16) target.usec=target.usec*10+digit;
    }
    if(s[19] || target.sec-now.sec>4 || target.sec-now.sec < -4) _exit(3);
    long delta=(target.sec-now.sec)*1000000+target.usec-now.usec;
    if(delta>3100000 || delta< -3100000) _exit(3);
    _exit(settimeofday(&target,0) ? 4 : 0);
}
