#include <stddef.h>

int main(void) {
    const int values[] = { 17, 25 };
    return values[0] + values[1] == 42 ? 0 : 1;
}
