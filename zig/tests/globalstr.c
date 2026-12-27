char banner[] = "TinyOS";
char buf[16] = "abc";
int main() {
    printf("%s %s\n", banner, buf);
    return banner[0];
}
