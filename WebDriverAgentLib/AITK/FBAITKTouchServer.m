/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import "FBAITKTouchServer.h"

#if TARGET_OS_IOS

#import <mach/mach_time.h>
#import <time.h>

#import "FBAITKFastTouchEngine.h"
#import "FBAITKRuntime.h"
#import "FBLogger.h"

@interface FBAITKTouchClientBuffer : NSObject
@property (nonatomic, assign) NSUInteger clientID;
@property (nonatomic, strong) NSMutableData *buffer;
@end

@implementation FBAITKTouchClientBuffer
@end

@interface FBAITKTouchServer ()
@property (nonatomic, strong) FBTCPSocket *socket;
@property (nonatomic, strong) NSMapTable<id, FBAITKTouchClientBuffer *> *clientBuffers;
@property (nonatomic, assign) NSUInteger nextClientID;
@property (nonatomic, assign, readwrite) uint16_t port;
@end

@implementation FBAITKTouchServer

- (instancetype)initWithPort:(uint16_t)port interface:(nullable NSString *)interface
{
  self = [super init];
  if (self) {
    _port = port;
    _socket = [[FBTCPSocket alloc] initWithPort:port];
    _socket.interface = interface;
    _socket.delegate = self;
    _clientBuffers = [NSMapTable mapTableWithKeyOptions:(NSPointerFunctionsOptions)(NSMapTableObjectPointerPersonality | NSMapTableStrongMemory)
                                           valueOptions:(NSPointerFunctionsOptions)NSMapTableStrongMemory];
    _nextClientID = 1;
  }
  return self;
}

- (BOOL)startWithError:(NSError **)error
{
  if (![self.socket startWithError:error]) {
    return NO;
  }
  self.port = self.socket.port;
  [FBAITKRuntime sharedRuntime].activeTouchServerPort = self.port;
  return YES;
}

- (void)stop
{
  [self.socket stop];
  @synchronized (self.clientBuffers) {
    [self.clientBuffers removeAllObjects];
    [FBAITKRuntime sharedRuntime].touchClientsCount = 0;
  }
}

- (void)didClientConnect:(nw_connection_t)newClient
{
  FBAITKTouchClientBuffer *entry = [FBAITKTouchClientBuffer new];
  entry.buffer = [NSMutableData data];
  @synchronized (self.clientBuffers) {
    entry.clientID = self.nextClientID++;
    [self.clientBuffers setObject:entry forKey:newClient];
    [FBAITKRuntime sharedRuntime].touchClientsCount = self.clientBuffers.count;
  }
}

- (void)client:(nw_connection_t)client didReceiveData:(NSData *)data
{
  NSMutableArray<NSData *> *lines = [NSMutableArray array];
  NSUInteger clientID = 0;
  @synchronized (self.clientBuffers) {
    FBAITKTouchClientBuffer *entry = [self.clientBuffers objectForKey:client];
    if (nil == entry) {
      return;
    }
    clientID = entry.clientID;
    [entry.buffer appendData:data];
    if (entry.buffer.length > 4 * 1024 * 1024) {
      [FBLogger log:@"AITK touch client exceeded buffer cap; resetting"];
      [entry.buffer setLength:0];
      return;
    }
    NSData *newline = [NSData dataWithBytes:"\n" length:1];
    while (YES) {
      NSRange range = [entry.buffer rangeOfData:newline options:(NSDataSearchOptions)0 range:NSMakeRange(0, entry.buffer.length)];
      if (NSNotFound == range.location) {
        break;
      }
      if (range.location > 0) {
        [lines addObject:[entry.buffer subdataWithRange:NSMakeRange(0, range.location)]];
      }
      [entry.buffer replaceBytesInRange:NSMakeRange(0, range.location + 1) withBytes:NULL length:0];
    }
  }

  for (NSData *lineData in lines) {
    __weak typeof(self) weakSelf = self;
    dispatch_async([FBAITKRuntime sharedRuntime].controlQueue, ^{
      __strong typeof(weakSelf) strongSelf = weakSelf;
      if (nil == strongSelf) {
        return;
      }
      [strongSelf processLineData:lineData clientID:clientID client:client];
    });
  }
}

- (void)processLineData:(NSData *)lineData clientID:(NSUInteger)clientID client:(nw_connection_t)client
{
  @autoreleasepool {
    NSError *jsonError = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:lineData options:(NSJSONReadingOptions)0 error:&jsonError];
    if (![parsed isKindOfClass:NSDictionary.class]) {
      [self sendReply:@{ @"ok": @NO, @"error": jsonError.localizedDescription ?: @"Invalid JSON command" } toClient:client];
      return;
    }
    NSDictionary<NSString *, id> *cmd = (NSDictionary<NSString *, id> *)parsed;
    id seq = cmd[@"seq"] ?: NSNull.null;
    NSString *op = [cmd[@"op"] isKindOfClass:NSString.class] ? (NSString *)cmd[@"op"] : @"";
    FBAITKFastTouchEngine *engine = [FBAITKFastTouchEngine sharedEngine];

    if ([op isEqualToString:@"ping"]) {
      [self sendReply:@{ @"seq": seq, @"ok": @YES, @"persistent": @(engine.persistentTouchSupported) } toClient:client];
      return;
    }

    uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    NSError *execError = nil;
    if ([op isEqualToString:@"touch"]) {
      NSString *action = [cmd[@"action"] isKindOfClass:NSString.class] ? (NSString *)cmd[@"action"] : @"";
      NSInteger pointerId = [cmd[@"pointerId"] isKindOfClass:NSNumber.class] ? [cmd[@"pointerId"] integerValue] : 0;
      double xVal = [cmd[@"x"] isKindOfClass:NSNumber.class] ? [cmd[@"x"] doubleValue] : 0.0;
      double yVal = [cmd[@"y"] isKindOfClass:NSNumber.class] ? [cmd[@"y"] doubleValue] : 0.0;
      CGPoint pt = CGPointMake((CGFloat)xVal, (CGFloat)yVal);
      UIInterfaceOrientation ori = [cmd[@"interfaceOrientation"] isKindOfClass:NSNumber.class]
        ? (UIInterfaceOrientation)[cmd[@"interfaceOrientation"] integerValue]
        : UIInterfaceOrientationUnknown;
      long long displayID = [cmd[@"displayId"] isKindOfClass:NSNumber.class] ? [cmd[@"displayId"] longLongValue] : 0;
      BOOL persistent = engine.persistentTouchSupported;
      BOOL ok = [engine executeStreamingTouchForClientID:clientID
                                               pointerId:pointerId
                                                  action:action
                                                   point:pt
                                             orientation:ori
                                               displayID:displayID
                                          outPersistent:&persistent
                                                   error:&execError];
      double elapsedMs = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0) / 1e6;
      NSMutableDictionary<NSString *, id> *reply = [@{
        @"seq": seq,
        @"ok": @(ok),
        @"persistent": @(persistent),
        @"latencyMs": @(elapsedMs),
      } mutableCopy];
      if (nil != execError) {
        reply[@"error"] = execError.localizedDescription ?: @"Touch error";
      }
      [self sendReply:reply toClient:client];
      return;
    }

    BOOL ok = [engine executePayload:cmd outDetails:nil error:&execError];
    double elapsedMs = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0) / 1e6;
    NSMutableDictionary<NSString *, id> *reply = [@{
      @"seq": seq,
      @"ok": @(ok),
      @"persistent": @(engine.persistentTouchSupported),
      @"latencyMs": @(elapsedMs),
    } mutableCopy];
    if (nil != execError) {
      reply[@"error"] = execError.localizedDescription ?: @"Action error";
    }
    [self sendReply:reply toClient:client];
  }
}

- (void)sendReply:(NSDictionary<NSString *, id> *)reply toClient:(nw_connection_t)client
{
  NSData *json = [NSJSONSerialization dataWithJSONObject:reply options:(NSJSONWritingOptions)0 error:nil];
  if (nil == json) {
    return;
  }
  NSMutableData *line = [json mutableCopy];
  [line appendBytes:"\n" length:1];
  [self.socket writeData:line toClient:client];
}

- (void)didClientDisconnect:(nw_connection_t)client
{
  NSUInteger clientID = 0;
  @synchronized (self.clientBuffers) {
    FBAITKTouchClientBuffer *entry = [self.clientBuffers objectForKey:client];
    if (nil != entry) {
      clientID = entry.clientID;
      [self.clientBuffers removeObjectForKey:client];
    }
    [FBAITKRuntime sharedRuntime].touchClientsCount = self.clientBuffers.count;
  }
  if (clientID > 0) {
    dispatch_async([FBAITKRuntime sharedRuntime].controlQueue, ^{
      [[FBAITKFastTouchEngine sharedEngine] releaseAllTouchesForClientID:clientID];
    });
  }
  nw_connection_cancel(client);
}

@end

#endif
