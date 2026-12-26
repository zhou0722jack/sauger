#import <Foundation/Foundation.h>
#include <vector>

int main() {
    @autoreleasepool {
        const std::vector<NSUInteger> lengths = { [@"Sauger" length] };
        return lengths.front() == 6 ? 0 : 1;
    }
}
