#import "ObjCExceptions.h"

NSErrorDomain const LAObjCExceptionErrorDomain = @"app.listenarc.objc-exception";

@implementation LAObjCExceptions

+ (BOOL)catchException:(NS_NOESCAPE void (^)(void))block error:(NSError *_Nullable *_Nullable)error {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            NSString *description = [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: @"no reason"];
            *error = [NSError errorWithDomain:LAObjCExceptionErrorDomain code:1
                                     userInfo:@{NSLocalizedDescriptionKey: description}];
        }
        return NO;
    }
}

@end
