/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import "FBAITKFastHierarchy.h"

#if TARGET_OS_IOS

#import <mach/mach_time.h>
#import <math.h>
#import <time.h>
#import <XCTest/XCTest.h>
@import UniformTypeIdentifiers;

#import "FBAITKFastImageProcessor.h"
#import "FBAITKRuntime.h"
#import "FBElementTypeTransformer.h"
#import "FBErrorBuilder.h"
#import "FBMacros.h"
#import "FBScreen.h"
#import "FBScreenshot.h"
#import "FBXCAXClientProxy.h"
#import "FBXCElementSnapshot.h"
#import "FBXCElementSnapshotWrapper.h"
#import "FBXCElementSnapshotWrapper+Helpers.h"
#import "XCAXClient_iOS+FBSnapshotReqParams.h"
#import "XCTestPrivateSymbols.h"
#import "XCUIApplication+FBHelpers.h"
#import "XCUIApplication.h"
#import "XCUIElement+FBUtilities.h"
#import "XCUIElement+FBWebDriverAttributes.h"
#import "XCUIScreen.h"

@implementation FBAITKFastHierarchy

+ (nullable NSDictionary<NSString *, id> *)serializeSnapshot:(id<FBXCElementSnapshot>)snapshot
                                                       depth:(NSUInteger)depth
                                                    maxDepth:(NSUInteger)maxDepth
                                                 maxChildren:(NSUInteger)maxChildren
                                                 visibleOnly:(BOOL)visibleOnly
                                                  deadlineNs:(uint64_t)deadlineNs
                                                screenBounds:(CGRect)screenBounds
                                                  outVisible:(nullable BOOL *)outVisible
                                                   truncated:(BOOL *)truncated
{
  if (NULL != outVisible) {
    *outVisible = NO;
  }
  if (depth > maxDepth) {
    if (truncated) {
      *truncated = YES;
    }
    return nil;
  }
  if (deadlineNs > 0 && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) >= deadlineNs) {
    if (truncated) {
      *truncated = YES;
    }
    return nil;
  }

  FBXCElementSnapshotWrapper *wrapped = [FBXCElementSnapshotWrapper ensureWrapped:snapshot];
  if (nil == wrapped) {
    return nil;
  }

  CGRect rawFrame = wrapped.wdFrame;
  CGFloat rx = isfinite(rawFrame.origin.x) ? rawFrame.origin.x : 0.0;
  CGFloat ry = isfinite(rawFrame.origin.y) ? rawFrame.origin.y : 0.0;
  CGFloat rw = (isfinite(rawFrame.size.width) && rawFrame.size.width >= 0.0) ? rawFrame.size.width : 0.0;
  CGFloat rh = (isfinite(rawFrame.size.height) && rawFrame.size.height >= 0.0) ? rawFrame.size.height : 0.0;

  NSDictionary *additionalAttrs = snapshot.additionalAttributes;
  NSNumber *visObj = (nil != additionalAttrs && nil != FB_XCAXAIsVisibleAttribute)
    ? additionalAttrs[FB_XCAXAIsVisibleAttribute]
    : nil;
  BOOL isVisible = NO;
  if (nil != visObj) {
    isVisible = visObj.boolValue;
  } else if (0 == depth) {
    isVisible = YES;
  } else if (rw > 0.0 && rh > 0.0) {
    CGRect nodeRect = CGRectMake(rx, ry, rw, rh);
    isVisible = !CGRectIsEmpty(screenBounds) ? CGRectIntersectsRect(nodeRect, screenBounds) : YES;
  }

  NSString *wdName = wrapped.wdName;
  NSString *wdLabel = wrapped.wdLabel;
  NSNumber *accObj = (nil != additionalAttrs && nil != FB_XCAXAIsElementAttribute)
    ? additionalAttrs[FB_XCAXAIsElementAttribute]
    : nil;
  BOOL isAccessible = nil != accObj
    ? accObj.boolValue
    : (0ULL != snapshot.traits || (nil != wdLabel && wdLabel.length > 0) || (nil != wdName && wdName.length > 0));

  NSMutableArray<NSDictionary<NSString *, id> *> *childrenOut = nil;
  BOOL anyChildVisible = NO;
  NSArray *rawChildren = snapshot.children;
  if (nil != rawChildren && rawChildren.count > 0 && depth < maxDepth) {
    childrenOut = [NSMutableArray arrayWithCapacity:MIN(rawChildren.count, maxChildren)];
    NSUInteger emitted = 0;
    for (id<FBXCElementSnapshot> childSnapshot in rawChildren) {
      if (emitted >= maxChildren) {
        if (truncated) {
          *truncated = YES;
        }
        break;
      }
      @autoreleasepool {
        BOOL childVisible = NO;
        NSDictionary<NSString *, id> *childDict = [self serializeSnapshot:childSnapshot
                                                                    depth:(depth + 1)
                                                                 maxDepth:maxDepth
                                                              maxChildren:maxChildren
                                                              visibleOnly:visibleOnly
                                                               deadlineNs:deadlineNs
                                                             screenBounds:screenBounds
                                                               outVisible:&childVisible
                                                                truncated:truncated];
        if (nil != childDict) {
          [childrenOut addObject:childDict];
          emitted++;
          if (childVisible) {
            anyChildVisible = YES;
          }
        }
      }
      if (NULL != truncated && *truncated && deadlineNs > 0 && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) >= deadlineNs) {
        break;
      }
    }
  }

  if (anyChildVisible) {
    isVisible = YES;
  }
  if (visibleOnly && depth > 0 && !isVisible && (nil == childrenOut || 0 == childrenOut.count)) {
    if (NULL != outVisible) {
      *outVisible = NO;
    }
    return nil;
  }
  if (NULL != outVisible) {
    *outVisible = isVisible;
  }

  NSString *typeStr = [FBElementTypeTransformer shortStringWithElementType:snapshot.elementType];
  NSMutableDictionary<NSString *, id> *node = [NSMutableDictionary dictionaryWithCapacity:11];
  node[@"type"] = typeStr;
  node[@"rawIdentifier"] = FBValueOrNull([snapshot.identifier isEqualToString:@""] ? nil : snapshot.identifier);
  node[@"name"] = FBValueOrNull(wdName);
  node[@"value"] = FBValueOrNull(wrapped.wdValue);
  node[@"label"] = FBValueOrNull(wdLabel);
  node[@"rect"] = @{
    @"x": @(rx),
    @"y": @(ry),
    @"width": @(rw),
    @"height": @(rh),
  };
  node[@"isEnabled"] = @([wrapped isWDEnabled]);
  node[@"isVisible"] = @(isVisible);
  node[@"visible"] = @(isVisible);
  node[@"isAccessible"] = @(isAccessible);
  if (nil != childrenOut && childrenOut.count > 0) {
    node[@"children"] = childrenOut;
  }
  return node;
}

+ (nullable NSDictionary<NSString *, id> *)captureHierarchyForApplication:(nullable XCUIApplication *)app
                                                               maxDepth:(NSUInteger)maxDepth
                                                            maxChildren:(NSUInteger)maxChildren
                                                            visibleOnly:(BOOL)visibleOnly
                                                             deadlineMs:(NSUInteger)deadlineMs
                                                           outTruncated:(nullable BOOL *)outTruncated
                                                                  error:(NSError **)error
{
  XCUIApplication *targetApp = app ?: XCUIApplication.fb_activeApplication;
  if (nil == targetApp) {
    if (error) {
      *error = [[[FBErrorBuilder builder] withDescription:@"No active application available for hierarchy capture"] build];
    }
    return nil;
  }

  NSUInteger boundedDepth = maxDepth > 0 ? MIN(maxDepth, (NSUInteger)128) : 50;
  NSUInteger boundedChildren = maxChildren > 0 ? MIN(maxChildren, (NSUInteger)5000) : 500;
  uint64_t deadlineNs = deadlineMs > 0
    ? clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + ((uint64_t)MIN(deadlineMs, (NSUInteger)60000) * NSEC_PER_MSEC)
    : 0;

  id axElem = [targetApp valueForKey:@"accessibilityElement"];
  NSDictionary<NSString *, id> *reqParams = @{
    FBSnapshotMaxDepthKey: @(boundedDepth),
    FBSnapshotMaxChildrenKey: @(boundedChildren),
  };
  NSError *snapshotError = nil;
  id<FBXCElementSnapshot> rootSnapshot = nil;
  if (nil != axElem) {
    rootSnapshot = [[FBXCAXClientProxy sharedClient] snapshotForElement:axElem
                                                             attributes:FBStandardAttributeNames()
                                                             parameters:reqParams
                                                                  error:&snapshotError];
  }
  if (nil == rootSnapshot || (0 == rootSnapshot.children.count && XCUIElementTypeAny == rootSnapshot.elementType)) {
    @try {
      id<FBXCElementSnapshot> fallbackSnapshot = [targetApp fb_standardSnapshot];
      if (nil != fallbackSnapshot) {
        rootSnapshot = fallbackSnapshot;
        snapshotError = nil;
      }
    } @catch (NSException *ex) {
      if (nil == snapshotError) {
        snapshotError = [[[FBErrorBuilder builder] withDescription:(ex.reason ?: @"Fallback standard snapshot failed")] build];
      }
    }
  }
  if (nil == rootSnapshot) {
    if (error) {
      *error = snapshotError ?: [[[FBErrorBuilder builder] withDescription:@"Failed to capture accessibility snapshot"] build];
    }
    return nil;
  }

  CGRect screenBounds = CGRectZero;
  CGRect rootFrame = rootSnapshot.frame;
  if (isfinite(rootFrame.origin.x)
      && isfinite(rootFrame.origin.y)
      && isfinite(rootFrame.size.width)
      && isfinite(rootFrame.size.height)
      && rootFrame.size.width > 0.0
      && rootFrame.size.height > 0.0) {
    screenBounds = rootFrame;
  } else {
    FBAITKRuntime *runtime = [FBAITKRuntime sharedRuntime];
    CGFloat scale = runtime.screenScale > 0.0 ? runtime.screenScale : 3.0;
    CGRect natBounds = runtime.nativeScreenBounds;
    CGFloat ptW = CGRectGetWidth(natBounds) / scale;
    CGFloat ptH = CGRectGetHeight(natBounds) / scale;
    if (ptW > 0.0 && ptH > 0.0) {
      UIInterfaceOrientation ori = [runtime currentInterfaceOrientationWithApp:targetApp];
      BOOL isLandscape = UIInterfaceOrientationIsLandscape(ori);
      CGFloat portraitW = MIN(ptW, ptH);
      CGFloat portraitH = MAX(ptW, ptH);
      screenBounds = CGRectMake(0.0,
                                0.0,
                                isLandscape ? portraitH : portraitW,
                                isLandscape ? portraitW : portraitH);
    }
  }

  BOOL truncated = NO;
  NSDictionary<NSString *, id> *tree = [self serializeSnapshot:rootSnapshot
                                                         depth:0
                                                      maxDepth:boundedDepth
                                                   maxChildren:boundedChildren
                                                   visibleOnly:visibleOnly
                                                    deadlineNs:deadlineNs
                                                  screenBounds:screenBounds
                                                    outVisible:NULL
                                                     truncated:&truncated];
  if (NULL != outTruncated) {
    *outTruncated = truncated;
  }
  return tree;
}

+ (nullable NSData *)captureScreenshotWithFormat:(NSString *)format
                                         maxSize:(NSUInteger)maxSize
                                         quality:(double)quality
                                     orientation:(NSInteger)orientation
                                    outPixelSize:(nullable CGSize *)outPixelSize
                                           error:(NSError **)error
{
  (void)orientation;
  BOOL wantsJpeg = [format.lowercaseString isEqualToString:@"jpg"] || [format.lowercaseString isEqualToString:@"jpeg"];
  XCUIScreen *screen = [FBScreen currentScreenWithError:nil] ?: XCUIScreen.mainScreen;
  double clampedQuality = MAX(0.05, MIN(1.0, quality > 0.0 ? quality : (wantsJpeg ? 0.85 : 1.0)));

  UTType *targetUTI = wantsJpeg ? UTTypeJPEG : UTTypePNG;
  NSData *rawData = [FBScreenshot takeInOriginalResolutionWithScreenID:screen.displayID
                                                    compressionQuality:wantsJpeg ? clampedQuality : 1.0
                                                                   uti:targetUTI
                                                               timeout:8.0
                                                                 error:error];
  if (nil == rawData || 0 == rawData.length) {
    return nil;
  }

  if (!wantsJpeg && 0 == maxSize && NULL == outPixelSize) {
    return rawData;
  }

  size_t outW = 0;
  size_t outH = 0;
  NSData *processed = [FBAITKFastImageProcessor processedImageDataFromData:rawData
                                                                 targetUTI:targetUTI
                                                                   maxSize:maxSize
                                                        compressionQuality:(CGFloat)clampedQuality
                                                            fixOrientation:YES
                                                                  outWidth:&outW
                                                                 outHeight:&outH
                                                        outExifOrientation:NULL];
  if (NULL != outPixelSize) {
    *outPixelSize = CGSizeMake((CGFloat)outW, (CGFloat)outH);
  }
  return processed ?: rawData;
}

@end

#endif
