#import "HarmonyObjCCatch.h"

@implementation HarmonyObjCCatch
+ (BOOL)perform:(NS_NOESCAPE void (^)(void))block error:(NSError **)error {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            *error = [NSError errorWithDomain:@"HarmonyObjCCatch" code:1
                userInfo:@{NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: @""]}];
        }
        return NO;
    }
}
@end
