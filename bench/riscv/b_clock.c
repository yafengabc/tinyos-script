int main() {
int t0;
int t1;
int i;
int s;
t0 = uptime();
i = 0;
s = 0;
while (i < 200000) {
s = s + i * 3;
i = i + 1;
}
t1 = uptime();
printf("t0=%d\n", t0);
printf("s=%d\n", s);
printf("d=%d\n", t1 - t0);
return 0;
}
