#include <stdio.h>
__attribute__((objc_root_class)) @interface Math
+ (int)answer;
@end
@implementation Math
+ (int)answer { return 42; }
@end
int main() { printf("%d\n", [Math answer]); return 0; }
