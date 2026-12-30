#import <Foundation/Foundation.h>

// PSListController lives in the private Preferences framework, which does
// not ship a .tbd in the public SDK. Declare the small surface we use and
// resolve the class at runtime inside the Settings process
// (-Wl,-undefined,dynamic_lookup in the Makefile), the same approach the
// original repository's Preferences bundle used.
@interface PSListController : NSObject {
    NSArray *_specifiers;
}
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
@end

@interface AANRootListController : PSListController
@end
