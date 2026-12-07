// The app's Objective-C bridging header (project.yml).
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const LAObjCExceptionErrorDomain;

/// Runs `block` and turns an Objective-C exception it raises into an error.
/// Swift cannot catch exceptions, and Core ML raises one from some GPU
/// predictions on device instead of returning an error.
@interface LAObjCExceptions : NSObject
+ (BOOL)catchException:(NS_NOESCAPE void (^)(void))block error:(NSError *_Nullable *_Nullable)error;
@end

NS_ASSUME_NONNULL_END
