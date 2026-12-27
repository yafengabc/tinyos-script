unsigned char gb = 200;
short gs = -1234;
long long gl = 1234567;
int main() {
    gb += 100;
    gs = gs / 10;
    gl = gl * 1000;
    return gb + (-gs) + (int)(gl % 97);
}
