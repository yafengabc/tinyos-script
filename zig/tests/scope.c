int main() {
    int x = 3;
    {
        int x = 7;
        x = x + 1;
    }
    return x * 10;
}
