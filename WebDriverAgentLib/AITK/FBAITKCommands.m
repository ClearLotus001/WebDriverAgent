/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import "FBAITKCommands.h"

#if TARGET_OS_IOS

#import <mach/mach_time.h>
#import <time.h>

#import "FBAITKFastHierarchy.h"
#import "FBAITKFastTouchEngine.h"
#import "FBAITKRawResponsePayload.h"
#import "FBAITKRuntime.h"
#import "FBAlert.h"
#import "FBCommandStatus.h"
#import "FBConfiguration.h"
#import "FBLogger.h"
#import "FBPasteboard.h"
#import "FBResponsePayload.h"
#import "FBRoute.h"
#import "FBRouteRequest.h"
#import "XCUIApplication+FBHelpers.h"
#import "XCUIApplication.h"
#import "XCUIDevice+FBHelpers.h"
#import "XCUIElement+FBTyping.h"

static NSUInteger FBAITKUIntParam(NSDictionary *params, NSString *key, NSUInteger fallback)
{
  id raw = params[key];
  if (nil == raw || [raw isKindOfClass:NSNull.class]) {
    return fallback;
  }
  NSInteger val = [raw integerValue];
  return val > 0 ? (NSUInteger)val : fallback;
}

static BOOL FBAITKBoolParam(NSDictionary *params, NSString *key, BOOL fallback)
{
  id raw = params[key];
  if (nil == raw || [raw isKindOfClass:NSNull.class]) {
    return fallback;
  }
  if ([raw isKindOfClass:NSString.class]) {
    NSString *s = ((NSString *)raw).lowercaseString;
    if ([s isEqualToString:@"1"] || [s isEqualToString:@"true"] || [s isEqualToString:@"yes"]) {
      return YES;
    }
    if ([s isEqualToString:@"0"] || [s isEqualToString:@"false"] || [s isEqualToString:@"no"]) {
      return NO;
    }
  }
  return [raw boolValue];
}

static double FBAITKQualityParam(NSDictionary *params, NSString *key, double fallback)
{
  id raw = params[key];
  if (nil == raw || [raw isKindOfClass:NSNull.class]) {
    return fallback;
  }
  double val = [raw doubleValue];
  if (val <= 0.0) {
    return fallback;
  }
  if (val > 1.0) {
    val /= 100.0;
  }
  return MAX(0.05, MIN(1.0, val));
}

@implementation FBAITKCommands

#pragma mark - <FBCommandHandler>

+ (NSArray *)routes
{
  FBAITKRuntime *runtime = [FBAITKRuntime sharedRuntime];
  dispatch_queue_t screenshotQueue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
  return @[
    // Phase 1: 1-RTT meta/capability negotiation, isolated fast touch, keep-awake, stream config & telemetry
    [[[FBRoute GET:@"/aitk/meta"].withoutSession onQueue:runtime.metaQueue]
     respondWithTarget:self action:@selector(handleGetMeta:)],
    [[[FBRoute POST:@"/aitk/actions"].withoutSession onQueue:dispatch_get_main_queue()]
     respondWithTarget:self action:@selector(handleFastActions:)],
    [[[FBRoute POST:@"/aitk/keepAwake"].withoutSession onQueue:runtime.metaQueue]
     respondWithTarget:self action:@selector(handleKeepAwake:)],
    [[[FBRoute POST:@"/aitk/stream/config"].withoutSession onQueue:runtime.metaQueue]
     respondWithTarget:self action:@selector(handleStreamConfig:)],
    [[[FBRoute GET:@"/aitk/diagnostics"].withoutSession onQueue:runtime.metaQueue]
     respondWithTarget:self action:@selector(handleGetDiagnostics:)],

    // Phase 3: binary screenshot, zero-block hierarchy, atomic observe, atomic input, alert settle, metrics & apps
    [[[FBRoute GET:@"/aitk/screenshot"].withoutSession onQueue:screenshotQueue]
     respondWithTarget:self action:@selector(handleGetScreenshot:)],
    [[[FBRoute GET:@"/aitk/source"].withoutSession onQueue:runtime.axQueue]
     respondWithTarget:self action:@selector(handleGetSource:)],
    [[[FBRoute GET:@"/aitk/observe"].withoutSession onQueue:screenshotQueue]
     respondWithTarget:self action:@selector(handleObserve:)],
    [[[FBRoute POST:@"/aitk/input/setText"].withoutSession onQueue:dispatch_get_main_queue()]
     respondWithTarget:self action:@selector(handleSetText:)],
    [[[FBRoute POST:@"/aitk/alerts/settle"].withoutSession onQueue:dispatch_get_main_queue()]
     respondWithTarget:self action:@selector(handleSettleAlerts:)],
    [[[FBRoute GET:@"/aitk/device/metrics"].withoutSession onQueue:runtime.metaQueue]
     respondWithTarget:self action:@selector(handleGetDeviceMetrics:)],
    [[[FBRoute POST:@"/aitk/apps/launch"].withoutSession onQueue:dispatch_get_main_queue()]
     respondWithTarget:self action:@selector(handleLaunchApp:)],
    [[[FBRoute POST:@"/aitk/apps/activate"].withoutSession onQueue:dispatch_get_main_queue()]
     respondWithTarget:self action:@selector(handleActivateApp:)],
    [[[FBRoute POST:@"/aitk/apps/terminate"].withoutSession onQueue:dispatch_get_main_queue()]
     respondWithTarget:self action:@selector(handleTerminateApp:)],
    [[[FBRoute POST:@"/aitk/apps/state"].withoutSession onQueue:dispatch_get_main_queue()]
     respondWithTarget:self action:@selector(handleAppState:)],
  ];
}

#pragma mark - Phase 1 Handlers

+ (id<FBResponsePayload>)handleGetMeta:(FBRouteRequest *)request
{
  BOOL includeActiveApp = FBAITKBoolParam(request.parameters, @"includeActiveApp", YES);
  NSDictionary<NSString *, id> *meta = [[FBAITKRuntime sharedRuntime] buildMetaDictionaryIncludingActiveApp:includeActiveApp];
  return FBAITKCompactJSONPayload(meta, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleFastActions:(FBRouteRequest *)request
{
  NSError *error = nil;
  NSDictionary<NSString *, id> *details = nil;
  BOOL ok = [[FBAITKFastTouchEngine sharedEngine] executePayload:request.arguments
                                                      outDetails:&details
                                                           error:&error];
  if (!ok) {
    return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:(error.localizedDescription ?: @"Fast action failed")
                                                                       traceback:nil]);
  }
  return FBAITKCompactJSONPayload(details ?: @{ @"ok": @YES }, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleKeepAwake:(FBRouteRequest *)request
{
  BOOL enabled = FBAITKBoolParam(request.arguments, @"enabled", YES);
  NSError *error = nil;
  BOOL ok = [[FBAITKRuntime sharedRuntime] setKeepAwakeEnabled:enabled error:&error];
  if (!ok) {
    return FBResponseWithUnknownError(error ?: [NSError errorWithDomain:@"com.aitk.wda"
                                                                   code:1
                                                               userInfo:@{NSLocalizedDescriptionKey: @"keepAwake failed"}]);
  }
  return FBAITKCompactJSONPayload(@{ @"enabled": @(enabled) }, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleStreamConfig:(FBRouteRequest *)request
{
  NSNumber *maxSize = [request.arguments[@"maxSize"] isKindOfClass:NSNumber.class] ? request.arguments[@"maxSize"] : nil;
  NSNumber *fps = [request.arguments[@"fps"] isKindOfClass:NSNumber.class] ? request.arguments[@"fps"] : nil;
  NSNumber *bitrate = [request.arguments[@"bitrate"] isKindOfClass:NSNumber.class] ? request.arguments[@"bitrate"] : nil;
  NSNumber *quality = [request.arguments[@"quality"] isKindOfClass:NSNumber.class] ? request.arguments[@"quality"] : nil;
  BOOL forceKeyframe = FBAITKBoolParam(request.arguments, @"forceKeyframe", NO);
  [[FBAITKRuntime sharedRuntime] updateStreamConfigWithMaxSize:maxSize
                                                           fps:fps
                                                       bitrate:bitrate
                                                       quality:quality
                                                 forceKeyframe:forceKeyframe];
  return FBAITKCompactJSONPayload(@{ @"updated": @YES }, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleGetDiagnostics:(FBRouteRequest *)request
{
  (void)request;
  return FBAITKCompactJSONPayload([[FBAITKRuntime sharedRuntime] diagnosticsDictionary], kHTTPStatusCodeOK);
}

#pragma mark - Phase 3 Handlers

+ (id<FBResponsePayload>)handleGetScreenshot:(FBRouteRequest *)request
{
  uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  NSString *format = [request.parameters[@"format"] isKindOfClass:NSString.class]
    ? request.parameters[@"format"]
    : @"png";
  NSUInteger maxSize = FBAITKUIntParam(request.parameters, @"maxSize", 0);
  double quality = FBAITKQualityParam(request.parameters, @"quality", 0.9);

  CGSize pixelSize = CGSizeZero;
  NSError *error = nil;
  NSData *data = [FBAITKFastHierarchy captureScreenshotWithFormat:format
                                                          maxSize:maxSize
                                                          quality:quality
                                                      orientation:0
                                                     outPixelSize:&pixelSize
                                                            error:&error];
  if (nil == data || 0 == data.length) {
    return FBResponseWithUnknownError(error ?: [NSError errorWithDomain:@"com.aitk.wda"
                                                                   code:2
                                                               userInfo:@{NSLocalizedDescriptionKey: @"Screenshot capture failed"}]);
  }

  BOOL isJpeg = [format.lowercaseString isEqualToString:@"jpg"] || [format.lowercaseString isEqualToString:@"jpeg"];
  NSString *contentType = isJpeg ? @"image/jpeg" : @"image/png";
  double elapsedMs = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0) / 1e6;
  FBAITKRuntime *runtime = [FBAITKRuntime sharedRuntime];
  UIInterfaceOrientation ori = [runtime currentInterfaceOrientationWithApp:nil];
  NSDictionary<NSString *, NSString *> *headers = @{
    @"X-AITK-Width": [NSString stringWithFormat:@"%lld", llround(pixelSize.width)],
    @"X-AITK-Height": [NSString stringWithFormat:@"%lld", llround(pixelSize.height)],
    @"X-AITK-Scale": [NSString stringWithFormat:@"%.2f", (double)(runtime.screenScale > 0.0 ? runtime.screenScale : 1.0)],
    @"X-AITK-Orientation": [NSString stringWithFormat:@"%ld", (long)ori],
    @"X-AITK-Capture-Ms": [NSString stringWithFormat:@"%.2f", elapsedMs],
  };
  return FBAITKBinaryPayload(data, contentType, headers, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleGetSource:(FBRouteRequest *)request
{
  uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  NSUInteger maxDepth = FBAITKUIntParam(request.parameters, @"maxDepth", 50);
  NSUInteger maxChildren = FBAITKUIntParam(request.parameters, @"maxChildren", 500);
  BOOL visibleOnly = FBAITKBoolParam(request.parameters, @"visibleOnly", NO);
  NSUInteger deadlineMs = FBAITKUIntParam(request.parameters, @"deadlineMs", 15000);

  NSError *error = nil;
  BOOL truncated = NO;
  XCUIApplication *activeApp = XCUIApplication.fb_activeApplication;
  NSDictionary<NSString *, id> *meta = [[FBAITKRuntime sharedRuntime] buildMetaDictionaryWithActiveApp:activeApp includeActiveApp:YES];
  NSDictionary<NSString *, id> *tree = [FBAITKFastHierarchy captureHierarchyForApplication:activeApp
                                                                                maxDepth:maxDepth
                                                                             maxChildren:maxChildren
                                                                             visibleOnly:visibleOnly
                                                                              deadlineMs:deadlineMs
                                                                            outTruncated:&truncated
                                                                                   error:&error];
  if (nil == tree) {
    return FBResponseWithUnknownError(error ?: [NSError errorWithDomain:@"com.aitk.wda"
                                                                   code:3
                                                               userInfo:@{NSLocalizedDescriptionKey: @"Hierarchy capture failed"}]);
  }
  double elapsedMs = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0) / 1e6;
  return FBAITKCompactJSONPayload(@{
    @"meta": meta,
    @"tree": tree,
    @"truncated": @(truncated),
    @"elapsedMs": @(elapsedMs),
  }, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleObserve:(FBRouteRequest *)request
{
  uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  NSString *format = [request.parameters[@"format"] isKindOfClass:NSString.class]
    ? request.parameters[@"format"]
    : @"png";
  NSString *encoding = [request.parameters[@"encoding"] isKindOfClass:NSString.class]
    ? ((NSString *)request.parameters[@"encoding"]).lowercaseString
    : @"binary";
  NSUInteger maxSize = FBAITKUIntParam(request.parameters, @"maxSize", 0);
  double quality = FBAITKQualityParam(request.parameters, @"quality", 0.9);
  NSUInteger maxDepth = FBAITKUIntParam(request.parameters, @"maxDepth", 50);
  NSUInteger maxChildren = FBAITKUIntParam(request.parameters, @"maxChildren", 500);
  BOOL visibleOnly = FBAITKBoolParam(request.parameters, @"visibleOnly", NO);
  NSUInteger deadlineMs = FBAITKUIntParam(request.parameters, @"deadlineMs", 15000);
  BOOL includeScreenshot = FBAITKBoolParam(request.parameters, @"includeScreenshot", YES);

  FBAITKRuntime *runtime = [FBAITKRuntime sharedRuntime];
  dispatch_group_t group = dispatch_group_create();

  __block NSDictionary<NSString *, id> *meta = nil;
  __block NSDictionary<NSString *, id> *tree = nil;
  __block BOOL truncated = NO;
  __block NSError *treeError = nil;

  __block NSData *screenshotData = nil;
  __block CGSize pixelSize = CGSizeZero;
  __block NSError *shotError = nil;

  dispatch_group_async(group, runtime.axQueue, ^{
    XCUIApplication *activeApp = XCUIApplication.fb_activeApplication;
    meta = [runtime buildMetaDictionaryWithActiveApp:activeApp includeActiveApp:YES];
    tree = [FBAITKFastHierarchy captureHierarchyForApplication:activeApp
                                                      maxDepth:maxDepth
                                                   maxChildren:maxChildren
                                                   visibleOnly:visibleOnly
                                                    deadlineMs:deadlineMs
                                                  outTruncated:&truncated
                                                         error:&treeError];
  });

  if (includeScreenshot) {
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      screenshotData = [FBAITKFastHierarchy captureScreenshotWithFormat:format
                                                                maxSize:maxSize
                                                                quality:quality
                                                            orientation:0
                                                           outPixelSize:&pixelSize
                                                                  error:&shotError];
    });
  }

  if (0 != dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30ULL * NSEC_PER_SEC)))) {
    return FBResponseWithUnknownError([NSError errorWithDomain:@"com.aitk.wda"
                                                          code:4
                                                      userInfo:@{NSLocalizedDescriptionKey: @"Observe timed out"}]);
  }
  if (nil == meta) {
    meta = [runtime buildMetaDictionaryIncludingActiveApp:YES];
  }
  if (nil == tree) {
    return FBResponseWithUnknownError(treeError ?: [NSError errorWithDomain:@"com.aitk.wda"
                                                                       code:4
                                                                   userInfo:@{NSLocalizedDescriptionKey: @"Observe hierarchy failed"}]);
  }
  if (includeScreenshot && (nil == screenshotData || 0 == screenshotData.length)) {
    return FBResponseWithUnknownError(shotError ?: [NSError errorWithDomain:@"com.aitk.wda"
                                                                       code:5
                                                                   userInfo:@{NSLocalizedDescriptionKey: @"Observe screenshot failed"}]);
  }

  double elapsedMs = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0) / 1e6;
  NSMutableDictionary<NSString *, id> *jsonBody = [@{
    @"meta": meta,
    @"tree": tree,
    @"truncated": @(truncated),
    @"elapsedMs": @(elapsedMs),
    @"screenshotFormat": format,
  } mutableCopy];
  if (pixelSize.width > 0.0 && pixelSize.height > 0.0) {
    jsonBody[@"width"] = @(llround(pixelSize.width));
    jsonBody[@"height"] = @(llround(pixelSize.height));
  }

  if ([encoding isEqualToString:@"json"]) {
    if (includeScreenshot && nil != screenshotData) {
      jsonBody[@"screenshotBase64"] = [screenshotData base64EncodedStringWithOptions:0];
    }
    return FBAITKCompactJSONPayload(jsonBody, kHTTPStatusCodeOK);
  }

  NSError *jsonError = nil;
  NSData *jsonData = [NSJSONSerialization dataWithJSONObject:jsonBody options:(NSJSONWritingOptions)0 error:&jsonError];
  if (nil == jsonData) {
    return FBResponseWithUnknownError(jsonError ?: [NSError errorWithDomain:@"com.aitk.wda"
                                                                       code:6
                                                                   userInfo:@{NSLocalizedDescriptionKey: @"Observe JSON serialization failed"}]);
  }
  uint32_t jsonLen = (uint32_t)jsonData.length;
  uint8_t lenBytes[4] = {
    (uint8_t)((jsonLen >> 24) & 0xFF),
    (uint8_t)((jsonLen >> 16) & 0xFF),
    (uint8_t)((jsonLen >> 8) & 0xFF),
    (uint8_t)(jsonLen & 0xFF),
  };
  NSUInteger totalCap = 4 + jsonData.length + (screenshotData ? screenshotData.length : 0);
  NSMutableData *packet = [NSMutableData dataWithCapacity:totalCap];
  [packet appendBytes:lenBytes length:4];
  [packet appendData:jsonData];
  if (includeScreenshot && nil != screenshotData) {
    [packet appendData:screenshotData];
  }
  return FBAITKBinaryPayload(packet,
                             @"application/octet-stream",
                             @{ @"X-AITK-Observe-Encoding": @"binary" },
                             kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleSetText:(FBRouteRequest *)request
{
  uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  id rawText = request.arguments[@"text"];
  if (![rawText isKindOfClass:NSString.class]) {
    return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"'text' string is required" traceback:nil]);
  }
  NSString *text = (NSString *)rawText;
  BOOL clearFirst = FBAITKBoolParam(request.arguments, @"clearFirst", NO);
  BOOL restorePasteboard = FBAITKBoolParam(request.arguments, @"restorePasteboard", NO);
  NSUInteger typingSpeed = FBAITKUIntParam(request.arguments, @"typingSpeed", 60);

  id rawX = request.arguments[@"x"];
  id rawY = request.arguments[@"y"];
  if ([rawX isKindOfClass:NSNumber.class] && [rawY isKindOfClass:NSNumber.class]) {
    NSError *tapErr = nil;
    NSMutableDictionary *tapPayload = [@{
      @"op": @"tap",
      @"x": rawX,
      @"y": rawY,
    } mutableCopy];
    id rawDisplayId = request.arguments[@"displayId"];
    if ([rawDisplayId isKindOfClass:NSNumber.class]) {
      tapPayload[@"displayId"] = rawDisplayId;
    }
    if (![[FBAITKFastTouchEngine sharedEngine] executePayload:tapPayload outDetails:NULL error:&tapErr]) {
      return FBResponseWithUnknownError(tapErr ?: [NSError errorWithDomain:@"com.aitk.wda" code:7 userInfo:@{NSLocalizedDescriptionKey: @"Pre-input tap failed"}]);
    }
  }

  NSData *savedPasteboardData = nil;
  if (restorePasteboard) {
    savedPasteboardData = [FBPasteboard dataForType:@"plaintext" error:nil];
  }

  if (clearFirst) {
    [[XCUIDevice sharedDevice] fb_performIOHIDEventWithPage:0x07
                                                      usage:0x9c
                                                   duration:0.01
                                                      error:nil];
  }

  NSError *typeError = nil;
  BOOL typed = text.length == 0 ? YES : FBTypeText(text, typingSpeed, &typeError);

  if (restorePasteboard && nil != savedPasteboardData) {
    [FBPasteboard setData:savedPasteboardData forType:@"plaintext" error:nil];
  }

  if (!typed) {
    return FBResponseWithUnknownError(typeError ?: [NSError errorWithDomain:@"com.aitk.wda"
                                                                       code:8
                                                                   userInfo:@{NSLocalizedDescriptionKey: @"Fast setText failed"}]);
  }
  double elapsedMs = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0) / 1e6;
  return FBAITKCompactJSONPayload(@{
    @"ok": @YES,
    @"length": @(text.length),
    @"elapsedMs": @(elapsedMs),
  }, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleSettleAlerts:(FBRouteRequest *)request
{
  NSString *action = [request.arguments[@"action"] isKindOfClass:NSString.class]
    ? ((NSString *)request.arguments[@"action"]).lowercaseString
    : @"accept";
  NSUInteger maxAttempts = MIN((NSUInteger)10, FBAITKUIntParam(request.arguments, @"maxAttempts", 3));
  NSArray *matchLabels = [request.arguments[@"matchLabels"] isKindOfClass:NSArray.class]
    ? request.arguments[@"matchLabels"]
    : nil;

  NSMutableArray<NSString *> *texts = [NSMutableArray array];
  NSUInteger handledCount = 0;

  for (NSUInteger attempt = 0; attempt < maxAttempts; attempt++) {
    FBAlert *alert = [FBAlert alertWithApplication:XCUIApplication.fb_systemApplication];
    if (!alert.isPresent) {
      XCUIApplication *activeApp = XCUIApplication.fb_activeApplication;
      if (nil != activeApp) {
        alert = [FBAlert alertWithApplication:activeApp];
      }
    }
    if (!alert.isPresent) {
      break;
    }

    NSString *alertText = alert.text;
    if (alertText.length > 0) {
      [texts addObject:alertText];
    }

    BOOL acted = NO;
    @try {
      if (matchLabels.count > 0) {
        NSArray *buttons = alert.buttonLabels;
        for (id candidate in matchLabels) {
          if ([candidate isKindOfClass:NSString.class] && [buttons containsObject:candidate]) {
            [alert clickAlertButton:(NSString *)candidate];
            acted = YES;
            break;
          }
        }
      }
      if (!acted) {
        if ([action isEqualToString:@"dismiss"]) {
          [alert dismiss];
        } else {
          [alert accept];
        }
        acted = YES;
      }
    } @catch (NSException *ex) {
      [FBLogger logFmt:@"AITK alerts settle exception: %@", ex.reason];
      break;
    }
    if (!acted) {
      break;
    }
    handledCount++;
  }

  return FBAITKCompactJSONPayload(@{
    @"settled": @(handledCount > 0),
    @"handledCount": @(handledCount),
    @"texts": texts,
  }, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleGetDeviceMetrics:(FBRouteRequest *)request
{
  (void)request;
  return FBAITKCompactJSONPayload([[FBAITKRuntime sharedRuntime] collectDeviceMetricsDictionary], kHTTPStatusCodeOK);
}

+ (nullable XCUIApplication *)aitkAppForRequest:(FBRouteRequest *)request
                                   outBundleId:(NSString * _Nullable * _Nullable)outBundleId
                                      outError:(id<FBResponsePayload> _Nullable * _Nullable)outError
{
  id rawBundle = request.arguments[@"bundleId"];
  if (![rawBundle isKindOfClass:NSString.class] || 0 == ((NSString *)rawBundle).length) {
    if (outError) {
      *outError = FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"'bundleId' string is required" traceback:nil]);
    }
    return nil;
  }
  NSString *bundleId = (NSString *)rawBundle;
  if (outBundleId) {
    *outBundleId = bundleId;
  }
  return [[XCUIApplication alloc] initWithBundleIdentifier:bundleId];
}

+ (id<FBResponsePayload>)handleLaunchApp:(FBRouteRequest *)request
{
  NSString *bundleId = nil;
  id<FBResponsePayload> errPayload = nil;
  XCUIApplication *app = [self aitkAppForRequest:request outBundleId:&bundleId outError:&errPayload];
  if (nil == app) {
    return errPayload ?: FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"'bundleId' string is required" traceback:nil]);
  }
  id rawArgs = request.arguments[@"arguments"];
  if ([rawArgs isKindOfClass:NSArray.class]) {
    app.launchArguments = (NSArray<NSString *> *)rawArgs;
  }
  id rawEnv = request.arguments[@"environment"];
  if ([rawEnv isKindOfClass:NSDictionary.class]) {
    app.launchEnvironment = (NSDictionary<NSString *, NSString *> *)rawEnv;
  }
  [app launch];
  return FBAITKCompactJSONPayload(@{
    @"bundleId": bundleId ?: @"",
    @"state": @((NSInteger)app.state),
    @"pid": @(app.processID),
  }, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleActivateApp:(FBRouteRequest *)request
{
  NSString *bundleId = nil;
  id<FBResponsePayload> errPayload = nil;
  XCUIApplication *app = [self aitkAppForRequest:request outBundleId:&bundleId outError:&errPayload];
  if (nil == app) {
    return errPayload ?: FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"'bundleId' string is required" traceback:nil]);
  }
  [app activate];
  return FBAITKCompactJSONPayload(@{
    @"bundleId": bundleId ?: @"",
    @"state": @((NSInteger)app.state),
    @"pid": @(app.processID),
  }, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleTerminateApp:(FBRouteRequest *)request
{
  NSString *bundleId = nil;
  id<FBResponsePayload> errPayload = nil;
  XCUIApplication *app = [self aitkAppForRequest:request outBundleId:&bundleId outError:&errPayload];
  if (nil == app) {
    return errPayload ?: FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"'bundleId' string is required" traceback:nil]);
  }
  [app terminate];
  return FBAITKCompactJSONPayload(@{
    @"bundleId": bundleId ?: @"",
    @"state": @((NSInteger)app.state),
  }, kHTTPStatusCodeOK);
}

+ (id<FBResponsePayload>)handleAppState:(FBRouteRequest *)request
{
  NSString *bundleId = nil;
  id<FBResponsePayload> errPayload = nil;
  XCUIApplication *app = [self aitkAppForRequest:request outBundleId:&bundleId outError:&errPayload];
  if (nil == app) {
    return errPayload ?: FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"'bundleId' string is required" traceback:nil]);
  }
  return FBAITKCompactJSONPayload(@{
    @"bundleId": bundleId ?: @"",
    @"state": @((NSInteger)app.state),
    @"pid": @(app.processID),
  }, kHTTPStatusCodeOK);
}

@end

#endif
