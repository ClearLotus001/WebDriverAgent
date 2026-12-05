/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import <Foundation/Foundation.h>
#import <WebDriverAgentLib/FBHTTPStatusCodes.h>
#import <WebDriverAgentLib/FBResponsePayload.h>

NS_ASSUME_NONNULL_BEGIN

/** Returns a compact (non-pretty-printed) W3C JSON response payload. */
id<FBResponsePayload> FBAITKCompactJSONPayload(id _Nullable value, HTTPStatusCode statusCode);

/** Returns a direct JSON object response payload (compact, not wrapped in WebDriver value envelope when raw=YES). */
id<FBResponsePayload> FBAITKRawJSONPayload(NSDictionary<NSString *, id> *dictionary, HTTPStatusCode statusCode);

/** Returns a binary response payload with explicit Content-Type and optional custom headers. */
id<FBResponsePayload> FBAITKBinaryPayload(NSData *data,
                                          NSString *contentType,
                                          NSDictionary<NSString *, NSString *> * _Nullable headers,
                                          HTTPStatusCode statusCode);

NS_ASSUME_NONNULL_END
