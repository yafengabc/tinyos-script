int counter = 5;
int table[8] = {1, 2, 3}; /* rest zero */
int total;

int bump(int by) {
    counter += by;
    return counter;
}
int main() {
    for (int i = 0; i < 8; i++) {
        total += table[i];
    }
    int a = bump(3);   /* 8 */
    int b = bump(10);  /* 18 */
    return total + a + b; /* 6 + 8 + 18 = 32 */
}
