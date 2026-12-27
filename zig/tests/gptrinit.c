int gx = 5;
int arr[4] = {10, 20, 30, 40};
struct P { int a; char name[6]; };
struct P gp = {7, "hello"};
struct Q { int *pi; struct P *pp; char *s; };
struct Q gq = {&gx, &gp, "qstr"};

int *p1 = &gx;
int *p2 = &arr[2];
int *p3 = arr;
int *p4 = arr + 1;
int *p5 = 1 + arr;
int *p6 = &arr[1] + 2;
char *msg = "global string";
char *tail = "wxyz" + 1;
char *namep = gp.name;
struct P *sp = &gp;
int **pp = &p1;
void *vp = &arr[0];
void *vc = (void *)&gx;
char *cs = (char *)&gx;
int *pc = (int *)arr;
int *parr[2] = {&gx, &arr[1]};
char *strs[3] = {"one", "two", 0};
int *nullp = 0;
int *nullp2 = (int *)0;
void *nullv = (void *)0;

int main() {
    char *qmsg = gq.s;
    printf("%d %d %d\n", *p1, *p2, *p3);
    printf("%d %d %d\n", *p4, *p5, *p6);
    printf("%s %s %d\n", msg, namep, sp->a);
    printf("%s %s %d\n", qmsg, gq.s, *gq.pi);
    printf("%s %s\n", tail, sp->name);
    printf("%s %s %d\n", strs[0], strs[1], strs[2] == 0);
    printf("%d %d %d\n", **pp, *(int *)vp, *(int *)vc);
    printf("%d %d %d\n", *(int *)pc, *(int *)cs, pc == arr);
    printf("%d %d %d\n", nullp == 0, nullp2 == 0, nullv == 0);
    printf("%d %d %d\n", vp == (void *)arr, parr[0] == &gx, parr[1] == &arr[1]);
    *pp = &arr[3];
    printf("%d %d %d\n", *p1, **pp, gx);
    printf("%d %d\n", *parr[1], p4 == &arr[1]);
    return (*p1 + *p3 + *p2 + **pp) % 256;
}
