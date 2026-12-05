/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import <Foundation/Foundation.h>
#import <WebDriverAgentLib/FBAITKRuntime.h>
#import <WebDriverAgentLib/FBTCPSocket.h>

NS_ASSUME_NONNULL_BEGIN

#if TARGET_OS_IOS

@interface FBAITKH264StreamServer : NSObject <FBTCPSocketDelegate, FBAITKVideoStreamControl>

@property (nonatomic, weak, nullable) FBTCPSocket *socket;

- (instancetype)init;
- (void)stopStreaming;

@end

#endif

NS_ASSUME_NONNULL_END
