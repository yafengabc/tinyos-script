int main() {
int t0;
int t1;
int i;
int s;
s = 0;
i = 0;
t0 = uptime();
while (i < 200000) {
i = i + 1;
}
t1 = uptime();
printf("empty=%d\n", t1 - t0);
i = 0;
t0 = uptime();
while (i < 200000) {
s = s + i;
i = i + 1;
}
t1 = uptime();
printf("body=%d\n", t1 - t0);
printf("s=%d\n", s);
return 0;
}
