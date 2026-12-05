/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import "FBAITKFastTouchEngine.h"

#if TARGET_OS_IOS

#import <mach/mach_time.h>
#import <stdatomic.h>
#import <time.h>

#import "FBAITKRuntime.h"
#import "FBConfiguration.h"
#import "FBErrorBuilder.h"
#import "FBLogger.h"
#import "XCPointerEventPath.h"
#import "XCSynthesizedEventRecord.h"
#import "XCUIDevice+FBHelpers.h"
#import "XCUIDevice.h"
#import "XCUIElement+FBTyping.h"

static NSString *const FBAITKTouchDomain = @"com.aitk.wda.touch";

static double FBAITKDoubleValue(id _Nullable raw, double fallback)
{
  if ([raw isKindOfClass:NSNumber.class] || [raw isKindOfClass:NSString.class]) {
    return [raw doubleValue];
  }
  return fallback;
}

@interface FBAITKStreamingPointerEntry : NSObject
@property (nonatomic, assign) CGPoint lastPoint;
@property (nonatomic, assign) UIInterfaceOrientation orientation;
@property (nonatomic, assign) long long displayID;
@end

@implementation FBAITKStreamingPointerEntry
@end

@interface FBAITKFastTouchEngine ()
@property (atomic, assign, readwrite) BOOL persistentTouchSupported;
@property (nonatomic, strong) NSMutableDictionary<NSString *, FBAITKStreamingPointerEntry *> *activePointers;
@end

@implementation FBAITKFastTouchEngine

+ (instancetype)sharedEngine
{
  static FBAITKFastTouchEngine *instance = nil;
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
    _persistentTouchSupported =
      [XCSynthesizedEventRecord instancesRespondToSelector:@selector(setBeginsPersistentState:)]
      && [XCSynthesizedEventRecord instancesRespondToSelector:@selector(setEndsPersistentState:)];
    _activePointers = [NSMutableDictionary dictionary];
  }
  return self;
}

- (UIInterfaceOrientation)resolvedOrientationFromNumber:(nullable NSNumber *)orientationNum
{
  if (nil != orientationNum) {
    NSInteger val = orientationNum.integerValue;
    if (val >= 1 && val <= 4) {
      return (UIInterfaceOrientation)val;
    }
  }
  return [[FBAITKRuntime sharedRuntime] currentInterfaceOrientationWithApp:nil];
}

- (long long)resolvedDisplayIDFromNumber:(nullable NSNumber *)displayIdNum
{
  if (nil != displayIdNum) {
    return displayIdNum.longLongValue;
  }
  return [FBAITKRuntime sharedRuntime].mainDisplayID;
}

- (XCSynthesizedEventRecord *)createRecordWithName:(NSString *)name
                                       displayID:(long long)displayID
                                     orientation:(UIInterfaceOrientation)orientation
{
  if (displayID > 0 && [XCSynthesizedEventRecord instancesRespondToSelector:@selector(initWithName:displayID:interfaceOrientation:)]) {
    return [[XCSynthesizedEventRecord alloc] initWithName:name
                                                displayID:(unsigned long long)displayID
                                     interfaceOrientation:(long long)orientation];
  }
  return [[XCSynthesizedEventRecord alloc] initWithName:name
                                   interfaceOrientation:(long long)orientation];
}

- (BOOL)synthesizeRecordDirect:(XCSynthesizedEventRecord *)record
                       timeout:(NSTimeInterval)timeoutSeconds
                         error:(NSError **)error
{
  uint64_t startNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  __block NSError *synthError = nil;
  __block BOOL synthSuccess = YES;
  __block atomic_bool didFinish = false;

  if ([NSThread isMainThread]) {
    @try {
      [[XCUIDevice.sharedDevice eventSynthesizer] synthesizeEvent:record completion:^(_Bool success, NSError *invokeError) {
        synthSuccess = (BOOL)success;
        synthError = invokeError;
        atomic_store_explicit(&didFinish, true, memory_order_release);
        CFRunLoopRef mainLoop = CFRunLoopGetMain();
        CFRunLoopStop(mainLoop);
        CFRunLoopWakeUp(mainLoop);
      }];
    } @catch (NSException *ex) {
      synthSuccess = NO;
      synthError = [NSError errorWithDomain:FBAITKTouchDomain
                                       code:3
                                   userInfo:@{NSLocalizedDescriptionKey: (ex.reason ?: @"Synthesize event raised exception")}];
      atomic_store_explicit(&didFinish, true, memory_order_release);
    }

    uint64_t timeoutNs = (uint64_t)(MAX(1.0, timeoutSeconds) * (double)NSEC_PER_SEC);
    uint64_t deadlineNs = startNs + timeoutNs;
    while (!atomic_load_explicit(&didFinish, memory_order_acquire)) {
      if (clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) >= deadlineNs) {
        if (error) {
          *error = [NSError errorWithDomain:FBAITKTouchDomain
                                       code:1
                                   userInfo:@{NSLocalizedDescriptionKey: @"Synthesize event timed out"}];
        }
        return NO;
      }
      CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    }
  } else {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
      @try {
        [[XCUIDevice.sharedDevice eventSynthesizer] synthesizeEvent:record completion:^(_Bool success, NSError *invokeError) {
          synthSuccess = (BOOL)success;
          synthError = invokeError;
          dispatch_semaphore_signal(sem);
        }];
      } @catch (NSException *ex) {
        synthSuccess = NO;
        synthError = [NSError errorWithDomain:FBAITKTouchDomain
                                         code:3
                                     userInfo:@{NSLocalizedDescriptionKey: (ex.reason ?: @"Synthesize event raised exception")}];
        dispatch_semaphore_signal(sem);
      }
    });

    int64_t timeoutNs = (int64_t)(MAX(1.0, timeoutSeconds) * (double)NSEC_PER_SEC);
    if (0 != dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, timeoutNs))) {
      if (error) {
        *error = [NSError errorWithDomain:FBAITKTouchDomain
                                     code:1
                                 userInfo:@{NSLocalizedDescriptionKey: @"Synthesize event timed out"}];
      }
      return NO;
    }
  }

  uint64_t elapsedNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - startNs;
  [[FBAITKRuntime sharedRuntime] recordControlLatencyMs:(double)elapsedNs / 1e6];

  if (nil != synthError || !synthSuccess) {
    if (error) {
      *error = synthError ?: [NSError errorWithDomain:FBAITKTouchDomain
                                                 code:2
                                             userInfo:@{NSLocalizedDescriptionKey: @"Synthesize event returned NO"}];
    }
    return NO;
  }
  return YES;
}

- (nullable XCPointerEventPath *)buildPointerPathFromItems:(NSArray<NSDictionary<NSString *, id> *> *)items
                                            outMaxOffset:(double *)outMaxOffset
                                                   error:(NSError **)error
{
  double offsetSec = 0.0;
  XCPointerEventPath *path = nil;
  BOOL isDown = NO;
  CGPoint currentPoint = CGPointZero;

  for (id rawItem in items) {
    if (![rawItem isKindOfClass:NSDictionary.class]) {
      continue;
    }
    NSDictionary<NSString *, id> *item = (NSDictionary<NSString *, id> *)rawItem;
    NSString *type = [item[@"type"] isKindOfClass:NSString.class] ? (NSString *)item[@"type"] : @"";
    if ([type isEqualToString:@"pause"]) {
      double durationSec = MAX(0.0, FBAITKDoubleValue(item[@"duration"], 0.0) / 1000.0);
      offsetSec += durationSec;
    } else if ([type isEqualToString:@"pointerMove"]) {
      double rawX = FBAITKDoubleValue(item[@"x"], (double)currentPoint.x);
      double rawY = FBAITKDoubleValue(item[@"y"], (double)currentPoint.y);
      NSString *origin = [item[@"origin"] isKindOfClass:NSString.class] ? (NSString *)item[@"origin"] : @"viewport";
      CGPoint nextPt = [origin isEqualToString:@"pointer"]
        ? CGPointMake(currentPoint.x + (CGFloat)rawX, currentPoint.y + (CGFloat)rawY)
        : CGPointMake((CGFloat)rawX, (CGFloat)rawY);
      double durationSec = MAX(0.0, FBAITKDoubleValue(item[@"duration"], 0.0) / 1000.0);
      offsetSec += durationSec;
      currentPoint = nextPt;
      if (isDown && nil != path) {
        [path moveToPoint:nextPt atOffset:offsetSec];
      }
    } else if ([type isEqualToString:@"pointerDown"]) {
      if (nil != item[@"x"] && nil != item[@"y"]) {
        currentPoint = CGPointMake((CGFloat)FBAITKDoubleValue(item[@"x"], (double)currentPoint.x),
                                   (CGFloat)FBAITKDoubleValue(item[@"y"], (double)currentPoint.y));
      }
      if (nil == path) {
        path = [[XCPointerEventPath alloc] initForTouchAtPoint:currentPoint offset:offsetSec];
      } else if (isDown) {
        [path liftUpAtOffset:offsetSec];
        [path pressDownAtOffset:offsetSec];
      } else {
        [path pressDownAtOffset:offsetSec];
      }
      isDown = YES;
    } else if ([type isEqualToString:@"pointerUp"]) {
      if (nil != path && isDown) {
        [path liftUpAtOffset:offsetSec];
      }
      isDown = NO;
    }
  }

  if (nil == path) {
    if (error) {
      *error = [[[FBErrorBuilder builder] withDescription:@"Pointer action list produced no touch path"] build];
    }
    return nil;
  }
  if (isDown) {
    [path liftUpAtOffset:offsetSec];
  }
  if (NULL != outMaxOffset) {
    *outMaxOffset = offsetSec;
  }
  return path;
}

- (BOOL)executePayload:(NSDictionary<NSString *, id> *)payload
            outDetails:(NSDictionary<NSString *, id> * _Nullable * _Nullable)outDetails
                 error:(NSError **)error
{
  uint64_t beginNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  UIInterfaceOrientation orientation = [self resolvedOrientationFromNumber:
    [payload[@"interfaceOrientation"] isKindOfClass:NSNumber.class] ? payload[@"interfaceOrientation"] : nil];
  long long displayID = [self resolvedDisplayIDFromNumber:
    [payload[@"displayId"] isKindOfClass:NSNumber.class] ? payload[@"displayId"] : nil];

  id rawActions = payload[@"actions"];
  if ([rawActions isKindOfClass:NSArray.class]) {
    NSArray *sequences = (NSArray *)rawActions;
    XCSynthesizedEventRecord *record = [self createRecordWithName:@"AITK Fast W3C"
                                                        displayID:displayID
                                                      orientation:orientation];
    double maxDurationSec = 0.0;
    NSUInteger pathCount = 0;
    NSError *lastPathErr = nil;
    for (id rawSeq in sequences) {
      if (![rawSeq isKindOfClass:NSDictionary.class]) {
        continue;
      }
      NSDictionary<NSString *, id> *seq = (NSDictionary<NSString *, id> *)rawSeq;
      NSArray *items = [seq[@"actions"] isKindOfClass:NSArray.class] ? seq[@"actions"] : nil;
      if (nil == items || 0 == items.count) {
        continue;
      }
      double pathOffset = 0.0;
      NSError *pathErr = nil;
      XCPointerEventPath *path = [self buildPointerPathFromItems:items outMaxOffset:&pathOffset error:&pathErr];
      if (nil == path) {
        if (nil != pathErr) {
          lastPathErr = pathErr;
        }
        continue;
      }
      maxDurationSec = MAX(maxDurationSec, pathOffset);
      [record addPointerEventPath:path];
      pathCount++;
    }
    if (0 == pathCount) {
      if (error) {
        *error = lastPathErr ?: [[[FBErrorBuilder builder] withDescription:@"No valid pointer event paths in actions"] build];
      }
      return NO;
    }
    BOOL ok = [self synthesizeRecordDirect:record timeout:maxDurationSec + 6.0 error:error];
    double elapsedMs = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - beginNs) / 1e6;
    if (NULL != outDetails) {
      *outDetails = @{ @"latencyMs": @(elapsedMs), @"interfaceOrientation": @((NSInteger)orientation) };
    }
    return ok;
  }

  NSString *op = [payload[@"op"] isKindOfClass:NSString.class] ? (NSString *)payload[@"op"] : @"";
  BOOL ok = NO;
  if ([op isEqualToString:@"tap"]) {
    CGPoint pt = CGPointMake((CGFloat)FBAITKDoubleValue(payload[@"x"], 0.0),
                             (CGFloat)FBAITKDoubleValue(payload[@"y"], 0.0));
    double durationSec = ([payload[@"durationMs"] isKindOfClass:NSNumber.class] || [payload[@"durationMs"] isKindOfClass:NSString.class])
      ? MAX(0.01, FBAITKDoubleValue(payload[@"durationMs"], 10.0) / 1000.0)
      : MAX(0.01, FBAITKDoubleValue(payload[@"duration"], 0.01));
    XCSynthesizedEventRecord *record = [self createRecordWithName:@"AITK Tap" displayID:displayID orientation:orientation];
    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:pt offset:0.0];
    [path liftUpAtOffset:durationSec];
    [record addPointerEventPath:path];
    ok = [self synthesizeRecordDirect:record timeout:durationSec + 5.0 error:error];
  } else if ([op isEqualToString:@"doubleTap"]) {
    CGPoint pt = CGPointMake((CGFloat)FBAITKDoubleValue(payload[@"x"], 0.0),
                             (CGFloat)FBAITKDoubleValue(payload[@"y"], 0.0));
    XCSynthesizedEventRecord *record = [self createRecordWithName:@"AITK DoubleTap" displayID:displayID orientation:orientation];
    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:pt offset:0.0];
    [path liftUpAtOffset:0.02];
    [path pressDownAtOffset:0.08];
    [path liftUpAtOffset:0.10];
    [record addPointerEventPath:path];
    ok = [self synthesizeRecordDirect:record timeout:5.0 error:error];
  } else if ([op isEqualToString:@"longPress"]) {
    CGPoint pt = CGPointMake((CGFloat)FBAITKDoubleValue(payload[@"x"], 0.0),
                             (CGFloat)FBAITKDoubleValue(payload[@"y"], 0.0));
    double durationSec = MAX(0.3, (([payload[@"durationMs"] isKindOfClass:NSNumber.class] || [payload[@"durationMs"] isKindOfClass:NSString.class])
                                   ? FBAITKDoubleValue(payload[@"durationMs"], 500.0) / 1000.0
                                   : FBAITKDoubleValue(payload[@"duration"], 0.5)));
    XCSynthesizedEventRecord *record = [self createRecordWithName:@"AITK LongPress" displayID:displayID orientation:orientation];
    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:pt offset:0.0];
    [path liftUpAtOffset:durationSec];
    [record addPointerEventPath:path];
    ok = [self synthesizeRecordDirect:record timeout:durationSec + 5.0 error:error];
  } else if ([op isEqualToString:@"swipe"]) {
    CGPoint fromPt = CGPointMake((CGFloat)FBAITKDoubleValue(payload[@"fromX"], 0.0),
                                 (CGFloat)FBAITKDoubleValue(payload[@"fromY"], 0.0));
    CGPoint toPt = CGPointMake((CGFloat)FBAITKDoubleValue(payload[@"toX"], 0.0),
                               (CGFloat)FBAITKDoubleValue(payload[@"toY"], 0.0));
    double preHoldSec = MAX(0.0, FBAITKDoubleValue(payload[@"preHoldMs"], 0.0) / 1000.0);
    double rawDuration = FBAITKDoubleValue(payload[@"duration"], 0.0);
    double moveSec = ([payload[@"durationMs"] isKindOfClass:NSNumber.class] || [payload[@"durationMs"] isKindOfClass:NSString.class])
      ? MAX(0.05, FBAITKDoubleValue(payload[@"durationMs"], 250.0) / 1000.0)
      : MAX(0.05, rawDuration > 0.0 ? rawDuration : 0.25);
    double postHoldSec = MAX(0.0, FBAITKDoubleValue(payload[@"postHoldMs"], 0.0) / 1000.0);
    XCSynthesizedEventRecord *record = [self createRecordWithName:@"AITK Swipe" displayID:displayID orientation:orientation];
    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:fromPt offset:preHoldSec];
    [path moveToPoint:toPt atOffset:preHoldSec + moveSec];
    [path liftUpAtOffset:preHoldSec + moveSec + postHoldSec];
    [record addPointerEventPath:path];
    ok = [self synthesizeRecordDirect:record timeout:preHoldSec + moveSec + postHoldSec + 5.0 error:error];
  } else if ([op isEqualToString:@"pressButton"]
             || [op isEqualToString:@"typeText"]
             || [op isEqualToString:@"homescreen"]
             || [op isEqualToString:@"lock"]
             || [op isEqualToString:@"unlock"]) {
    __block BOOL mainOk = NO;
    __block NSError *mainErr = nil;
    BOOL dispatched = FBAITKRunOnMainThreadSync(10.0, ^{
      NSError *innerErr = nil;
      if ([op isEqualToString:@"pressButton"]) {
        NSString *name = [payload[@"name"] isKindOfClass:NSString.class] ? (NSString *)payload[@"name"] : @"home";
        mainOk = [XCUIDevice.sharedDevice fb_pressButton:name forDuration:nil error:&innerErr];
      } else if ([op isEqualToString:@"typeText"]) {
        NSString *text = [payload[@"text"] isKindOfClass:NSString.class] ? (NSString *)payload[@"text"] : @"";
        NSUInteger freq = [payload[@"frequency"] isKindOfClass:NSNumber.class]
          ? [payload[@"frequency"] unsignedIntegerValue]
          : FBConfiguration.sharedInstance.maxTypingFrequency;
        mainOk = FBTypeText(text, freq, &innerErr);
      } else if ([op isEqualToString:@"homescreen"]) {
        mainOk = [XCUIDevice.sharedDevice fb_goToHomescreenWithError:&innerErr];
      } else if ([op isEqualToString:@"lock"]) {
        mainOk = [XCUIDevice.sharedDevice fb_lockScreen:&innerErr];
      } else if ([op isEqualToString:@"unlock"]) {
        mainOk = [XCUIDevice.sharedDevice fb_unlockScreen:&innerErr];
      }
      mainErr = innerErr;
    });
    if (!dispatched && nil == mainErr) {
      mainErr = [NSError errorWithDomain:FBAITKTouchDomain
                                    code:1
                                userInfo:@{NSLocalizedDescriptionKey: @"Main thread action timed out"}];
    }
    if (error && nil != mainErr) {
      *error = mainErr;
    }
    ok = mainOk;
  } else {
    if (error) {
      *error = [[[FBErrorBuilder builder] withDescriptionFormat:@"Unsupported fast action op '%@'", op] build];
    }
    return NO;
  }

  double elapsedMs = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - beginNs) / 1e6;
  if (NULL != outDetails) {
    *outDetails = @{ @"latencyMs": @(elapsedMs), @"interfaceOrientation": @((NSInteger)orientation) };
  }
  return ok;
}

- (BOOL)executeStreamingTouchForClientID:(NSUInteger)clientID
                               pointerId:(NSInteger)pointerId
                                  action:(NSString *)action
                                   point:(CGPoint)point
                             orientation:(UIInterfaceOrientation)orientation
                               displayID:(long long)displayID
                          outPersistent:(BOOL *)outPersistent
                                   error:(NSError **)error
{
  if (!self.persistentTouchSupported) {
    if (NULL != outPersistent) {
      *outPersistent = NO;
    }
    if (error) {
      *error = [[[FBErrorBuilder builder] withDescription:@"Persistent touch state is not supported on this runtime"] build];
    }
    return NO;
  }

  UIInterfaceOrientation effOri = UIInterfaceOrientationUnknown != orientation
    ? orientation
    : [[FBAITKRuntime sharedRuntime] currentInterfaceOrientationWithApp:nil];
  long long effDisplay = displayID > 0 ? displayID : [FBAITKRuntime sharedRuntime].mainDisplayID;
  NSString *key = [NSString stringWithFormat:@"%lu:%ld", (unsigned long)clientID, (long)pointerId];

  XCSynthesizedEventRecord *record = [self createRecordWithName:@"AITK Stream Touch"
                                                      displayID:effDisplay
                                                    orientation:effOri];
  XCPointerEventPath *path = nil;

  if ([action isEqualToString:@"down"]) {
    record.beginsPersistentState = YES;
    path = [[XCPointerEventPath alloc] initForTouchAtPoint:point offset:0.0];
    path.index = (unsigned long long)(MAX(0L, (long)pointerId) + 1);
    FBAITKStreamingPointerEntry *entry = [FBAITKStreamingPointerEntry new];
    entry.lastPoint = point;
    entry.orientation = effOri;
    entry.displayID = effDisplay;
    @synchronized (self.activePointers) {
      self.activePointers[key] = entry;
    }
  } else if ([action isEqualToString:@"move"]) {
    record.beginsPersistentState = YES;
    FBAITKStreamingPointerEntry *existing = nil;
    @synchronized (self.activePointers) {
      existing = self.activePointers[key];
      if (nil == existing) {
        existing = [FBAITKStreamingPointerEntry new];
        existing.orientation = effOri;
        existing.displayID = effDisplay;
        self.activePointers[key] = existing;
      }
      existing.lastPoint = point;
    }
    path = [[XCPointerEventPath alloc] initForTouchAtPoint:point offset:0.0];
    [path moveToPoint:point atOffset:0.001];
    path.index = (unsigned long long)(MAX(0L, (long)pointerId) + 1);
  } else if ([action isEqualToString:@"up"] || [action isEqualToString:@"cancel"]) {
    record.endsPersistentState = YES;
    @synchronized (self.activePointers) {
      [self.activePointers removeObjectForKey:key];
    }
    path = [[XCPointerEventPath alloc] initForTouchAtPoint:point offset:0.0];
    path.index = (unsigned long long)(MAX(0L, (long)pointerId) + 1);
    [path liftUpAtOffset:0.0];
  } else {
    if (error) {
      *error = [[[FBErrorBuilder builder] withDescriptionFormat:@"Invalid streaming touch action '%@'", action] build];
    }
    return NO;
  }

  [record addPointerEventPath:path];
  NSError *synthError = nil;
  BOOL ok = [self synthesizeRecordDirect:record timeout:2.5 error:&synthError];
  if (!ok) {
    // Only mark persistent touch unsupported if down/move itself failed due to unsupported state semantics.
    NSString *msg = synthError.localizedDescription.lowercaseString ?: @"";
    if ([msg containsString:@"persistent"] || [msg containsString:@"unbalanced"] || [msg containsString:@"unsupported"]) {
      self.persistentTouchSupported = NO;
    }
    @synchronized (self.activePointers) {
      [self.activePointers removeObjectForKey:key];
    }
    if (NULL != outPersistent) {
      *outPersistent = self.persistentTouchSupported;
    }
    if (error) {
      *error = synthError;
    }
    return NO;
  }
  if (NULL != outPersistent) {
    *outPersistent = self.persistentTouchSupported;
  }
  return YES;
}

- (void)releaseAllTouchesForClientID:(NSUInteger)clientID
{
  NSString *prefix = [NSString stringWithFormat:@"%lu:", (unsigned long)clientID];
  NSDictionary<NSString *, FBAITKStreamingPointerEntry *> *toRelease = nil;
  @synchronized (self.activePointers) {
    NSMutableDictionary<NSString *, FBAITKStreamingPointerEntry *> *matched = [NSMutableDictionary dictionary];
    for (NSString *key in self.activePointers.allKeys) {
      if ([key hasPrefix:prefix]) {
        matched[key] = self.activePointers[key];
        [self.activePointers removeObjectForKey:key];
      }
    }
    toRelease = matched.copy;
  }
  if (0 == toRelease.count || !self.persistentTouchSupported) {
    return;
  }
  for (NSString *key in toRelease) {
    FBAITKStreamingPointerEntry *entry = toRelease[key];
    if (nil == entry) {
      continue;
    }
    NSString *pointerStr = [key substringFromIndex:prefix.length];
    NSInteger pointerId = pointerStr.integerValue;
    XCSynthesizedEventRecord *record = [self createRecordWithName:@"AITK Cleanup Lift"
                                                        displayID:entry.displayID
                                                      orientation:entry.orientation];
    record.endsPersistentState = YES;
    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:entry.lastPoint offset:0.0];
    path.index = (unsigned long long)(MAX(0L, (long)pointerId) + 1);
    [path liftUpAtOffset:0.0];
    [record addPointerEventPath:path];
    [self synthesizeRecordDirect:record timeout:1.5 error:nil];
  }
}

@end

#endif
