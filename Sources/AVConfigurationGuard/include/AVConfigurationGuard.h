#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
// SDK setters can raise NSException; never allow it to cross into Swift.
FOUNDATION_EXPORT NSError * _Nullable EBAVConfigurationError(void (NS_NOESCAPE ^operation)(void));
NS_ASSUME_NONNULL_END
#import <CoreGraphics/CoreGraphics.h>
// Optional legacy WindowServer path, guarded to our PID and this exact window.
FOUNDATION_EXPORT CGImageRef _Nullable EBCaptureOwnWindow(uint32_t windowID) CF_RETURNS_RETAINED;
