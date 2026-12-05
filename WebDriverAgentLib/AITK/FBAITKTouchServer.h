/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import <Foundation/Foundation.h>
#import <WebDriverAgentLib/FBTCPSocket.h>

NS_ASSUME_NONNULL_BEGIN

#if TARGET_OS_IOS

@interface FBAITKTouchServer : NSObject <FBTCPSocketDelegate>

@property (nonatomic, readonly) uint16_t port;

- (instancetype)initWithPort:(uint16_t)port interface:(nullable NSString *)interface;
- (BOOL)startWithError:(NSError **)error;
- (void)stop;

@end

#endif

NS_ASSUME_NONNULL_END
