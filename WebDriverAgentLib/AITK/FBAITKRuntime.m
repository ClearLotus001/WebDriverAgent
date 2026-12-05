/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import "FBAITKRuntime.h"

#import <mach/mach.h>
#import <mach/mach_time.h>

#import "FBActiveAppDetectionPoint.h"
#import "FBConfiguration.h"
#import "FBErrorBuilder.h"
#import "FBLogger.h"
#import "FBScreen.h"
#import "FBXCTestDaemonsProxy.h"
#import "XCTMessagingChannel_RunnerToDaemon-Protocol.h"
#import "XCUIApplication+FBHelpers.h"
#import "XCUIApplication.h"
#import "XCUIDevice+FBHelpers.h"
#import "XCUIDevice.h"
#import "XCUIScreen.h"

static const NSUInteger FBAITKLatencyWindowSize = 128;
static const uint64_t FBAITKDefaultJetsamSoftMB = 160;

@interface FBAITKCancellationToken : NSObject
@property (nonatomic, assign) BOOL cancelled;
@end

@implementation FBAITKCancellationToken
@end

BOOL FBAITKRunOnMainThreadSync(NSTimeInterval timeoutSeconds, dispatch_block_t block)
{
  if ([NSThread isMainThread]) {
    block();
    return YES;
  }
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  FBAITKCancellationToken *token = [FBAITKCancellationToken new];
  dispatch_async(dispatch_get_main_queue(), ^{
    BOOL shouldRun = NO;
    @synchronized (token) {
      shouldRun = !token.cancelled;
    }
    if (shouldRun) {
      block();
    }
    dispatch_semaphore_signal(sem);
  });
  int64_t timeoutNs = (int64_t)(MAX(0.05, timeoutSeconds) * (double)NSEC_PER_SEC);
  BOOL completed = (0 == dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, timeoutNs)));
  if (!completed) {
    @synchronized (token) {
      token.cancelled = YES;
    }
  }
  return completed;
}

@interface FBAITKRuntime () {
  double _latencySamples[128];
  NSUInteger _latencyCursor;
  NSUInteger _latencyCount;
}

@property (nonatomic, copy, readwrite) NSString *deviceModel;
@property (nonatomic, copy, readwrite) NSString *deviceName;
@property (nonatomic, copy, readwrite) NSString *systemName;
@property (nonatomic, copy, readwrite) NSString *systemVersion;
@property (nonatomic, copy, readwrite) NSString *vendorUUID;
@property (nonatomic, assign, readwrite) BOOL isPad;
@property (nonatomic, assign, readwrite) CGFloat screenScale;
@property (nonatomic, assign, readwrite) CGRect nativeScreenBounds;
@property (nonatomic, assign, readwrite) NSInteger maximumFramesPerSecond;
@property (nonatomic, assign, readwrite) long long mainDisplayID;
@property (nonatomic, assign, readwrite) unsigned long long physicalMemoryBytes;
@property (atomic, assign, readwrite) BOOL keepAwakeEnabled;

@property (nonatomic, assign) uint64_t mjpegSentFrames;
@property (nonatomic, assign) uint64_t mjpegSentBytes;
@property (nonatomic, assign) uint64_t mjpegDroppedFrames;
@property (nonatomic, assign) uint64_t h264EncodedFrames;
@property (nonatomic, assign) uint64_t h264EncodedBytes;
@property (nonatomic, assign) uint64_t h264DroppedFrames;
@property (nonatomic, assign) uint64_t h264Keyframes;
@property (nonatomic, strong) NSObject *telemetryLock;
@property (nonatomic, assign) BOOL warmedUp;

@end

@implementation FBAITKRuntime

+ (instancetype)sharedRuntime
{
  static FBAITKRuntime *instance = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[self alloc] init];
  });
  return instance;
}

- (instancetype)init
{
  self = [super init];
  if (self) {
    dispatch_queue_attr_t controlAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_queue_attr_t metaAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_USER_INITIATED, 0);
    dispatch_queue_attr_t axAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    _controlQueue = dispatch_queue_create("com.aitk.wda.control", controlAttr);
    _metaQueue = dispatch_queue_create("com.aitk.wda.meta", metaAttr);
    _axQueue = dispatch_queue_create("com.aitk.wda.ax", axAttr);
    _telemetryLock = [NSObject new];
    _deviceModel = @"iPhone";
    _deviceName = @"iOS";
    _systemName = @"iOS";
    _systemVersion = @"0.0";
    _vendorUUID = @"unknown";
    _isPad = NO;
    _screenScale = 3.0;
    _nativeScreenBounds = CGRectMake(0.0, 0.0, 1179.0, 2556.0);
    _maximumFramesPerSecond = 60;
    _mainDisplayID = 0;
    _physicalMemoryBytes = NSProcessInfo.processInfo.physicalMemory;
    _httpPort = 8100;
  }
  return self;
}

- (void)warmUpOnMainThread
{
  dispatch_block_t capture = ^{
#if !TARGET_OS_WATCH
    UIDevice *device = UIDevice.currentDevice;
    self.deviceModel = device.model ?: @"iPhone";
    self.deviceName = device.name ?: @"iOS";
    self.systemName = device.systemName ?: @"iOS";
    self.systemVersion = device.systemVersion ?: @"0.0";
    self.vendorUUID = device.identifierForVendor.UUIDString ?: @"unknown";
    self.isPad = (device.userInterfaceIdiom == UIUserInterfaceIdiomPad);
#if TARGET_OS_IOS
    device.batteryMonitoringEnabled = YES;
    (void)[FBActiveAppDetectionPoint sharedInstance];
#endif
    UIScreen *mainScreen = UIScreen.mainScreen;
    if ([mainScreen respondsToSelector:@selector(maximumFramesPerSecond)]) {
      NSInteger maxFps = mainScreen.maximumFramesPerSecond;
      self.maximumFramesPerSecond = maxFps > 0 ? maxFps : 60;
    }
    XCUIScreen *xcScreen = [FBScreen currentScreenWithError:nil] ?: XCUIScreen.mainScreen;
    CGRect xcBounds = xcScreen.bounds;
    double xcScale = xcScreen.scale;
    if (CGRectGetWidth(xcBounds) > 0.0 && CGRectGetHeight(xcBounds) > 0.0 && xcScale > 0.0) {
      self.nativeScreenBounds = xcBounds;
      self.screenScale = (CGFloat)xcScale;
    } else {
      self.screenScale = mainScreen.scale > 0.0 ? mainScreen.scale : 3.0;
      self.nativeScreenBounds = mainScreen.nativeBounds;
    }
    self.mainDisplayID = xcScreen.displayID;
#else
    self.mainDisplayID = [FBScreen displayID];
#endif
    self.physicalMemoryBytes = NSProcessInfo.processInfo.physicalMemory;
    self.warmedUp = YES;
  };
  FBAITKRunOnMainThreadSync(2.0, capture);
}

- (uint64_t)currentPhysFootprintBytes
{
  task_vm_info_data_t vmInfo;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count);
  if (kr != KERN_SUCCESS) {
    return 0;
  }
  return (uint64_t)vmInfo.phys_footprint;
}

- (uint64_t)jetsamSoftLimitBytes
{
  NSString *envLimit = NSProcessInfo.processInfo.environment[@"AITK_JETSAM_SOFT_MB"];
  if (envLimit.length > 0) {
    long long parsed = [envLimit longLongValue];
    if (parsed >= 24 && parsed <= 1024) {
      return (uint64_t)parsed * 1024ULL * 1024ULL;
    }
  }
  return FBAITKDefaultJetsamSoftMB * 1024ULL * 1024ULL;
}

- (BOOL)isUnderMemoryPressure
{
  return [self currentPhysFootprintBytes] > [self jetsamSoftLimitBytes];
}

- (NSUInteger)effectiveMaxPixelSizeForRequested:(NSUInteger)requestedMaxSize
{
  uint64_t footprint = [self currentPhysFootprintBytes];
  uint64_t softLimit = [self jetsamSoftLimitBytes];
  if (footprint > softLimit + (softLimit / 3ULL)) {
    return MIN(requestedMaxSize, (NSUInteger)720);
  }
  if (footprint > softLimit) {
    return MIN(requestedMaxSize, (NSUInteger)960);
  }
  return requestedMaxSize;
}

- (NSUInteger)effectiveMaxFpsForRequested:(NSUInteger)requestedFps
{
  uint64_t footprint = [self currentPhysFootprintBytes];
  uint64_t softLimit = [self jetsamSoftLimitBytes];
  if (footprint > softLimit + (softLimit / 3ULL)) {
    return MIN(requestedFps, (NSUInteger)15);
  }
  if (footprint > softLimit) {
    return MIN(requestedFps, (NSUInteger)24);
  }
  return requestedFps;
}

- (void)recordControlLatencyMs:(double)latencyMs
{
  @synchronized (self.telemetryLock) {
    _latencySamples[_latencyCursor % FBAITKLatencyWindowSize] = latencyMs;
    _latencyCursor++;
    if (_latencyCount < FBAITKLatencyWindowSize) {
      _latencyCount++;
    }
  }
}

- (void)recordMjpegFramesSent:(NSUInteger)frames bytes:(NSUInteger)bytes dropped:(NSUInteger)dropped
{
  @synchronized (self.telemetryLock) {
    self.mjpegSentFrames += (uint64_t)frames;
    self.mjpegSentBytes += (uint64_t)bytes;
    self.mjpegDroppedFrames += (uint64_t)dropped;
  }
}

- (void)recordH264FrameEncodedBytes:(NSUInteger)bytes dropped:(NSUInteger)dropped isKeyframe:(BOOL)isKeyframe
{
  @synchronized (self.telemetryLock) {
    if (bytes > 0) {
      self.h264EncodedFrames += 1;
      self.h264EncodedBytes += (uint64_t)bytes;
      if (isKeyframe) {
        self.h264Keyframes += 1;
      }
    }
    self.h264DroppedFrames += (uint64_t)dropped;
  }
}

- (NSDictionary<NSString *, id> *)diagnosticsDictionary
{
  double p50 = 0.0;
  double p95 = 0.0;
  NSUInteger countSnapshot = 0;
  uint64_t mFrames = 0;
  uint64_t mBytes = 0;
  uint64_t mDrops = 0;
  uint64_t hFrames = 0;
  uint64_t hBytes = 0;
  uint64_t hDrops = 0;
  uint64_t hKeys = 0;

  @synchronized (self.telemetryLock) {
    countSnapshot = _latencyCount;
    if (countSnapshot > 0) {
      NSMutableArray<NSNumber *> *sorted = [NSMutableArray arrayWithCapacity:countSnapshot];
      for (NSUInteger i = 0; i < countSnapshot; i++) {
        [sorted addObject:@(_latencySamples[i])];
      }
      [sorted sortUsingSelector:@selector(compare:)];
      p50 = sorted[countSnapshot / 2].doubleValue;
      double rawIdx = MIN((double)(countSnapshot - 1), floor((double)countSnapshot * 0.95));
      NSUInteger p95Idx = (NSUInteger)rawIdx;
      p95 = sorted[p95Idx].doubleValue;
    }
    mFrames = self.mjpegSentFrames;
    mBytes = self.mjpegSentBytes;
    mDrops = self.mjpegDroppedFrames;
    hFrames = self.h264EncodedFrames;
    hBytes = self.h264EncodedBytes;
    hDrops = self.h264DroppedFrames;
    hKeys = self.h264Keyframes;
  }

  uint64_t footprint = [self currentPhysFootprintBytes];
  uint64_t softLimit = [self jetsamSoftLimitBytes];
  return @{
    @"memoryFootprintBytes": @(footprint),
    @"memorySoftLimitBytes": @(softLimit),
    @"underMemoryPressure": @(footprint > softLimit),
    @"controlLatencySampleCount": @(countSnapshot),
    @"controlLatencyP50Ms": @(p50),
    @"controlLatencyP95Ms": @(p95),
    @"mjpeg": @{
      @"clients": @(self.mjpegClientsCount),
      @"sentFrames": @(mFrames),
      @"sentBytes": @(mBytes),
      @"droppedFrames": @(mDrops),
    },
    @"h264": @{
      @"clients": @(self.h264ClientsCount),
      @"encodedFrames": @(hFrames),
      @"encodedBytes": @(hBytes),
      @"droppedFrames": @(hDrops),
      @"keyframes": @(hKeys),
    },
    @"touchStream": @{
      @"clients": @(self.touchClientsCount),
      @"port": @(self.activeTouchServerPort),
    },
    @"keepAwakeEnabled": @(self.keepAwakeEnabled),
  };
}

- (void)updateStreamConfigWithMaxSize:(nullable NSNumber *)maxSize
                                  fps:(nullable NSNumber *)fps
                              bitrate:(nullable NSNumber *)bitrate
                              quality:(nullable NSNumber *)quality
                        forceKeyframe:(BOOL)forceKeyframe
{
  FBConfiguration.sharedInstance.mjpegShouldFixOrientation = YES;
  if (nil != fps && fps.integerValue > 0) {
    FBConfiguration.sharedInstance.mjpegServerFramerate = (NSUInteger)MIN((NSInteger)60, MAX((NSInteger)1, fps.integerValue));
  }
  if (nil != quality && quality.integerValue > 0) {
    FBConfiguration.sharedInstance.mjpegServerScreenshotQuality = (NSUInteger)MIN((NSInteger)100, MAX((NSInteger)5, quality.integerValue));
  } else if (FBConfiguration.sharedInstance.mjpegServerScreenshotQuality <= 25) {
    FBConfiguration.sharedInstance.mjpegServerScreenshotQuality = 55;
  }
  if (nil != maxSize && maxSize.doubleValue > 0.0 && self.nativeScreenBounds.size.height > 0.0) {
    CGFloat maxPx = MAX(self.nativeScreenBounds.size.width, self.nativeScreenBounds.size.height);
    if (maxPx > 0.0) {
      double pct = MAX(15.0, MIN(100.0, (maxSize.doubleValue / (double)maxPx) * 100.0));
      if (pct >= 95.0) {
        pct = 100.0;
      }
      FBConfiguration.sharedInstance.mjpegScalingFactor = pct;
    }
  }
  id<FBAITKVideoStreamControl> h264Server = self.activeH264StreamServer;
  if (nil != h264Server) {
    [h264Server updateStreamConfigWithMaxSize:maxSize
                                          fps:fps
                                      bitrate:bitrate
                                      quality:quality
                                forceKeyframe:forceKeyframe];
  }
}

#if TARGET_OS_IOS

static UIInterfaceOrientation FBAITKMapDeviceToInterfaceOrientation(UIDeviceOrientation devOri)
{
  if (UIDeviceOrientationPortrait == devOri) {
    return UIInterfaceOrientationPortrait;
  } else if (UIDeviceOrientationPortraitUpsideDown == devOri) {
    return UIInterfaceOrientationPortraitUpsideDown;
  } else if (UIDeviceOrientationLandscapeLeft == devOri) {
    return UIInterfaceOrientationLandscapeRight;
  } else if (UIDeviceOrientationLandscapeRight == devOri) {
    return UIInterfaceOrientationLandscapeLeft;
  }
  return UIInterfaceOrientationUnknown;
}

- (UIInterfaceOrientation)currentInterfaceOrientationWithApp:(nullable XCUIApplication *)app
{
  if (nil != app) {
    UIInterfaceOrientation appOri = app.interfaceOrientation;
    if (UIInterfaceOrientationUnknown != appOri) {
      return appOri;
    }
  }
  UIDeviceOrientation devOri = XCUIDevice.sharedDevice.orientation;
  UIInterfaceOrientation mapped = FBAITKMapDeviceToInterfaceOrientation(devOri);
  if (UIInterfaceOrientationUnknown != mapped) {
    return mapped;
  }
  XCUIApplication *fallbackApp = app ?: XCUIApplication.fb_activeApplication;
  UIInterfaceOrientation fallbackOri = fallbackApp.interfaceOrientation;
  return UIInterfaceOrientationUnknown != fallbackOri ? fallbackOri : UIInterfaceOrientationPortrait;
}

- (NSString *)orientationNameForInterfaceOrientation:(UIInterfaceOrientation)orientation
{
  if (UIInterfaceOrientationPortraitUpsideDown == orientation) {
    return @"UIA_DEVICE_ORIENTATION_PORTRAIT_UPSIDEDOWN";
  } else if (UIInterfaceOrientationLandscapeLeft == orientation) {
    return @"UIA_DEVICE_ORIENTATION_LANDSCAPELEFT";
  } else if (UIInterfaceOrientationLandscapeRight == orientation) {
    return @"UIA_DEVICE_ORIENTATION_LANDSCAPERIGHT";
  }
  return @"PORTRAIT";
}

- (BOOL)setKeepAwakeEnabled:(BOOL)enabled error:(NSError **)error
{
  id<XCTMessagingChannel_RunnerToDaemon> proxy = [FBXCTestDaemonsProxy testRunnerProxy];
  SEL targetSel = enabled
    ? @selector(_XCT_acquireUserPresenceAssertionWithReply:)
    : @selector(_XCT_clearUserPresenceAssertionWithReply:);
  if (![(NSObject *)proxy respondsToSelector:targetSel]) {
    if (error) {
      *error = [[[FBErrorBuilder builder]
                 withDescription:@"Current XCTest daemon does not support UserPresence assertions"]
                build];
    }
    return NO;
  }

  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block NSError *replyError = nil;
  void (^replyBlock)(NSError * _Nullable) = ^(NSError * _Nullable err) {
    replyError = err;
    dispatch_semaphore_signal(sem);
  };
  if (enabled) {
    [proxy _XCT_acquireUserPresenceAssertionWithReply:replyBlock];
  } else {
    [proxy _XCT_clearUserPresenceAssertionWithReply:replyBlock];
  }
  if (0 != dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2ULL * NSEC_PER_SEC)))) {
    if (error) {
      *error = [[[FBErrorBuilder builder] withDescription:@"UserPresence assertion timed out"] build];
    }
    return NO;
  }
  if (nil != replyError) {
    if (error) {
      *error = replyError;
    }
    return NO;
  }
  self.keepAwakeEnabled = enabled;
  return YES;
}

- (NSArray<NSString *> *)capabilitiesList
{
  return @[
    @"fast-actions",
    @"stream-touch",
    @"h264-stream",
    @"stream-config",
    @"observe",
    @"binary-screenshot",
    @"per-request-ax",
    @"parallel-lanes",
    @"metrics",
    @"apps",
    @"atomic-input",
    @"alerts-settle",
    @"keep-awake",
    @"exact-orientation",
  ];
}

- (NSDictionary<NSString *, id> *)buildMetaDictionaryIncludingActiveApp:(BOOL)includeActiveApp
{
  return [self buildMetaDictionaryWithActiveApp:nil includeActiveApp:includeActiveApp];
}

- (NSDictionary<NSString *, id> *)buildMetaDictionaryWithActiveApp:(nullable XCUIApplication *)activeApp
                                                  includeActiveApp:(BOOL)includeActiveApp
{
  if (!self.warmedUp) {
    [self warmUpOnMainThread];
  }

  XCUIApplication *resolvedApp = activeApp ?: (includeActiveApp ? XCUIApplication.fb_activeApplication : nil);
  UIInterfaceOrientation ori = [self currentInterfaceOrientationWithApp:resolvedApp];
  BOOL isLandscape = UIInterfaceOrientationIsLandscape(ori);

  XCUIScreen *screen = [FBScreen currentScreenWithError:nil] ?: XCUIScreen.mainScreen;
  CGRect xcBounds = screen.bounds;
  CGFloat natW = CGRectGetWidth(xcBounds);
  CGFloat natH = CGRectGetHeight(xcBounds);
  CGFloat scale = screen.scale > 0.0 ? (CGFloat)screen.scale : (self.screenScale > 0.0 ? self.screenScale : 3.0);
  if (natW <= 0.0 || natH <= 0.0) {
    natW = CGRectGetWidth(self.nativeScreenBounds);
    natH = CGRectGetHeight(self.nativeScreenBounds);
    scale = self.screenScale > 0.0 ? self.screenScale : scale;
  }

  CGFloat portraitPxW = MIN(natW, natH);
  CGFloat portraitPxH = MAX(natW, natH);
  CGFloat physW = isLandscape ? portraitPxH : portraitPxW;
  CGFloat physH = isLandscape ? portraitPxW : portraitPxH;
  CGFloat ptW = round(physW / scale);
  CGFloat ptH = round(physH / scale);

  NSMutableDictionary<NSString *, id> *result = [NSMutableDictionary dictionaryWithDictionary:@{
    @"aitkVersion": @"1.0",
    @"aitkCapabilities": [self capabilitiesList],
    @"model": self.deviceModel,
    @"name": self.deviceName,
    @"osName": self.systemName,
    @"osVersion": self.systemVersion,
    @"isPad": @(self.isPad),
    @"displayId": @(self.mainDisplayID),
    @"scale": @(scale),
    @"screenSize": @{
      @"width": @(ptW),
      @"height": @(ptH),
    },
    @"physicalSize": @{
      @"width": @(physW),
      @"height": @(physH),
    },
    @"interfaceOrientation": @((NSInteger)ori),
    @"orientationName": [self orientationNameForInterfaceOrientation:ori],
    @"isLocked": @([XCUIDevice sharedDevice].fb_isScreenLocked),
    @"ports": @{
      @"http": @(self.httpPort),
      @"mjpeg": @(FBConfiguration.sharedInstance.mjpegServerPort),
      @"control": @(self.activeTouchServerPort ?: (NSUInteger)FBConfiguration.sharedInstance.aitkTouchServerPort),
    },
  }];

  if (nil != resolvedApp) {
    NSString *appBundleId = resolvedApp.bundleID ?: @"unknown";
    result[@"activeApp"] = @{
      @"bundleId": appBundleId,
      @"pid": @(resolvedApp.processID),
      @"name": appBundleId,
    };
  }
  return result.copy;
}

- (NSDictionary<NSString *, id> *)collectDeviceMetricsDictionary
{
  if (!self.warmedUp) {
    [self warmUpOnMainThread];
  }

  __block float batteryLevel = -1.0f;
  __block NSInteger batteryState = 0;
  FBAITKRunOnMainThreadSync(0.5, ^{
    UIDevice *dev = UIDevice.currentDevice;
    if (!dev.isBatteryMonitoringEnabled) {
      dev.batteryMonitoringEnabled = YES;
    }
    batteryLevel = dev.batteryLevel;
    batteryState = (NSInteger)dev.batteryState;
  });

  unsigned long long diskTotal = 0;
  unsigned long long diskFree = 0;
  NSDictionary<NSFileAttributeKey, id> *fsAttrs = [NSFileManager.defaultManager attributesOfFileSystemForPath:NSHomeDirectory() error:nil];
  if (nil != fsAttrs) {
    diskTotal = [fsAttrs[NSFileSystemSize] unsignedLongLongValue];
    diskFree = [fsAttrs[NSFileSystemFreeSize] unsignedLongLongValue];
  }

  NSDictionary<NSString *, id> *meta = [self buildMetaDictionaryIncludingActiveApp:YES];
  uint64_t footprint = [self currentPhysFootprintBytes];

  return @{
    @"batteryLevel": @(batteryLevel),
    @"batteryState": @(batteryState),
    @"thermalState": @((NSInteger)NSProcessInfo.processInfo.thermalState),
    @"systemUptime": @(NSProcessInfo.processInfo.systemUptime),
    @"physicalMemory": @(self.physicalMemoryBytes),
    @"wdaFootprintBytes": @(footprint),
    @"diskTotalBytes": @(diskTotal),
    @"diskFreeBytes": @(diskFree),
    @"maximumFramesPerSecond": @(self.maximumFramesPerSecond),
    @"isLocked": meta[@"isLocked"] ?: @NO,
    @"activeApp": meta[@"activeApp"] ?: @{},
    @"screenSize": meta[@"screenSize"] ?: @{},
    @"physicalSize": meta[@"physicalSize"] ?: @{},
    @"scale": meta[@"scale"] ?: @(self.screenScale),
    @"interfaceOrientation": meta[@"interfaceOrientation"] ?: @(UIInterfaceOrientationPortrait),
    @"wifiIp": [XCUIDevice sharedDevice].fb_wifiIPAddress ?: NSNull.null,
  };
}

#endif

@end
