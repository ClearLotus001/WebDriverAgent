/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import "FBAITKRawResponsePayload.h"

#import "FBCommandStatus.h"
#import "FBLogger.h"
#import "FBSession.h"
#import "NSDictionary+FBUtf8SafeDictionary.h"
#import "RouteResponse.h"

@interface FBAITKBinaryPayloadObject : NSObject <FBResponsePayload>
@property (nonatomic, copy) NSData *data;
@property (nonatomic, copy) NSString *contentType;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *extraHeaders;
@property (nonatomic, assign) HTTPStatusCode statusCode;
@end

@implementation FBAITKBinaryPayloadObject

- (void)dispatchWithResponse:(RouteResponse *)response
{
  [response setHeader:@"Content-Type" value:self.contentType];
  if (nil != self.extraHeaders) {
    [self.extraHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *val, BOOL *stop) {
      [response setHeader:key value:val];
    }];
  }
  [response setStatusCode:self.statusCode];
  [response respondWithData:self.data];
}

@end

static NSData *FBAITKSerializeCompactJSON(NSDictionary *dict)
{
  NSError *error = nil;
  NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict options:(NSJSONWritingOptions)0 error:&error];
  if (nil == jsonData || nil == [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding]) {
    [FBLogger logFmt:@"AITK compact JSON serialization fallback due to: %@", error.localizedDescription];
    jsonData = [NSJSONSerialization dataWithJSONObject:[dict fb_utf8SafeDictionary]
                                               options:(NSJSONWritingOptions)0
                                                 error:&error];
  }
  return jsonData ?: [NSData data];
}

id<FBResponsePayload> FBAITKCompactJSONPayload(id _Nullable value, HTTPStatusCode statusCode)
{
  NSDictionary *envelope = @{
    @"value": value ?: NSNull.null,
    @"sessionId": [FBSession activeSession].identifier ?: NSNull.null,
  };
  return FBAITKBinaryPayload(FBAITKSerializeCompactJSON(envelope), @"application/json;charset=UTF-8", nil, statusCode);
}

id<FBResponsePayload> FBAITKRawJSONPayload(NSDictionary<NSString *, id> *dictionary, HTTPStatusCode statusCode)
{
  return FBAITKBinaryPayload(FBAITKSerializeCompactJSON(dictionary), @"application/json;charset=UTF-8", nil, statusCode);
}

id<FBResponsePayload> FBAITKBinaryPayload(NSData *data,
                                          NSString *contentType,
                                          NSDictionary<NSString *, NSString *> * _Nullable headers,
                                          HTTPStatusCode statusCode)
{
  FBAITKBinaryPayloadObject *payload = [FBAITKBinaryPayloadObject new];
  payload.data = data;
  payload.contentType = contentType;
  payload.extraHeaders = headers;
  payload.statusCode = statusCode;
  return payload;
}
