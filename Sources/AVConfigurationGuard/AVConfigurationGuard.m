#import "AVConfigurationGuard.h"
NSError * EBAVConfigurationError(void (NS_NOESCAPE ^operation)(void)) {
  @try { operation(); return nil; }
  @catch (NSException *exception) {
    return [NSError errorWithDomain:@"EditBetter.AVConfiguration" code:1
      userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"%@ — %@", exception.name, exception.reason ?: @"Invalid AV configuration"]}];
  }
}
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <unistd.h>
CGImageRef EBCaptureOwnWindow(uint32_t windowID) {
  CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow,windowID);
  bool owned = false;
  if (windows && CFArrayGetCount(windows) == 1) {
    CFDictionaryRef window = CFArrayGetValueAtIndex(windows,0);
    CFNumberRef pidValue = CFDictionaryGetValue(window,kCGWindowOwnerPID);
    int pid = 0;
    if (pidValue && CFNumberGetValue(pidValue,kCFNumberIntType,&pid) && pid == getpid()) owned = true;
  }
  if (windows) CFRelease(windows);
  if (!owned) return NULL;
  typedef CGImageRef (*Capture)(CGRect,CGWindowListOption,CGWindowID,CGWindowImageOption);
  Capture capture = (Capture)dlsym(RTLD_DEFAULT,"CGWindowListCreateImage");
  if (!capture) return NULL;
  return capture(CGRectNull,kCGWindowListOptionIncludingWindow,windowID,kCGWindowImageBoundsIgnoreFraming|kCGWindowImageBestResolution);
}
