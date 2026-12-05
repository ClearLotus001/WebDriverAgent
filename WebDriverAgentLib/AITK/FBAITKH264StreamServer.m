/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import "FBAITKH264StreamServer.h"

#if TARGET_OS_IOS

#import <mach/mach_time.h>
#import <time.h>
@import CoreMedia;
@import CoreVideo;
@import UniformTypeIdentifiers;
@import VideoToolbox;

#import "FBAITKFastImageProcessor.h"
#import "FBConfiguration.h"
#import "FBLogger.h"
#import "FBScreen.h"
#import "FBScreenshot.h"
#import "XCUIScreen.h"

static const uint8_t FBAITKH264FlagConfig = 0x01;
static const uint8_t FBAITKH264FlagKeyframe = 0x02;
static const NSUInteger FBAITKH264MaxPendingFramesPerClient = 2;
static const NSTimeInterval FBAITKH264FrameTimeout = 1.0;

@interface FBAITKH264ClientState : NSObject
@property (nonatomic, assign) NSUInteger pendingFrames;
@property (nonatomic, assign) BOOL sentInitialConfig;
@property (nonatomic, assign) BOOL needsKeyframe;
@property (nonatomic, assign) BOOL handshakeCompleted;
@end

@implementation FBAITKH264ClientState
@end

@interface FBAITKH264StreamServer () {
  VTCompressionSessionRef _Nullable _compressionSession;
  CVPixelBufferPoolRef _Nullable _pixelBufferPool;
  size_t _poolWidth;
  size_t _poolHeight;
  size_t _encodedWidth;
  size_t _encodedHeight;
}

@property (nonatomic, readonly) dispatch_queue_t captureQueue;
@property (nonatomic, readonly) dispatch_queue_t encodeQueue;
@property (nonatomic, readonly) NSMutableArray<nw_connection_t> *clients;
@property (nonatomic, readonly) NSMapTable<id, FBAITKH264ClientState *> *clientStates;

@property (atomic, assign) BOOL isStreaming;
@property (atomic, assign) BOOL isEncodingFrame;
@property (nonatomic, assign) BOOL isCaptureScheduled;
@property (nonatomic, assign) NSUInteger targetMaxSize;
@property (nonatomic, assign) NSUInteger targetFps;
@property (nonatomic, assign) NSUInteger targetBitrate;
@property (atomic, assign) BOOL forceNextKeyframe;
@property (nonatomic, assign) uint64_t startMonotonicNs;
@property (nonatomic, assign) uint64_t lastScreenshotHash;
@property (nonatomic, assign) uint64_t lastEncodedAtNs;
@property (nonatomic, assign) uint8_t currentOrientation;
@property (nonatomic, copy, nullable) NSData *lastConfigAnnexB;
@property (nonatomic, assign) NSUInteger consecutiveFailures;

- (void)handleEncodedSampleBuffer:(CMSampleBufferRef)sampleBuffer
                            flags:(VTEncodeInfoFlags)infoFlags
                           ptsUs:(uint64_t)ptsUs;

@end

static NSData *FBAITKBuildWirePacket(uint8_t flags,
                                     uint8_t orientation,
                                     uint16_t width,
                                     uint16_t height,
                                     uint64_t ptsUs,
                                     NSData *payload)
{
  uint8_t header[24];
  header[0] = 'A';
  header[1] = 'I';
  header[2] = 'H';
  header[3] = '4';
  header[4] = flags;
  header[5] = orientation;
  header[6] = (uint8_t)((width >> 8) & 0xFF);
  header[7] = (uint8_t)(width & 0xFF);
  header[8] = (uint8_t)((height >> 8) & 0xFF);
  header[9] = (uint8_t)(height & 0xFF);
  header[10] = 0;
  header[11] = 0;
  for (unsigned int i = 0; i < 8U; i++) {
    header[12U + i] = (uint8_t)((ptsUs >> (56U - i * 8U)) & 0xFF);
  }
  uint32_t len = (uint32_t)payload.length;
  header[20] = (uint8_t)((len >> 24) & 0xFF);
  header[21] = (uint8_t)((len >> 16) & 0xFF);
  header[22] = (uint8_t)((len >> 8) & 0xFF);
  header[23] = (uint8_t)(len & 0xFF);

  NSMutableData *packet = [NSMutableData dataWithCapacity:24 + payload.length];
  [packet appendBytes:header length:24];
  [packet appendData:payload];
  return packet;
}

static uint8_t FBAITKExifToUIOrientation(NSInteger exifOri)
{
  // iOS screenshots arrive in portrait raster order and encode display orientation in EXIF:
  // EXIF 1 -> Portrait (1), EXIF 3 -> PortraitUpsideDown (2), EXIF 6 -> LandscapeRight (3?), EXIF 8 -> LandscapeLeft (4?).
  if (3 == exifOri) {
    return 2;
  }
  if (8 == exifOri) {
    return 3;
  }
  if (6 == exifOri) {
    return 4;
  }
  return 1;
}

static void FBAITKH264CompressionCallback(void * _Nullable outputCallbackRefCon,
                                          void * _Nullable sourceFrameRefCon,
                                          OSStatus status,
                                          VTEncodeInfoFlags infoFlags,
                                          CMSampleBufferRef _Nullable sampleBuffer)
{
  uint64_t ptsUs = (uint64_t)(uintptr_t)sourceFrameRefCon;
  if (NULL == outputCallbackRefCon) {
    return;
  }
  FBAITKH264StreamServer *server = (__bridge FBAITKH264StreamServer *)outputCallbackRefCon;
  if (noErr != status || NULL == sampleBuffer || !CMSampleBufferDataIsReady(sampleBuffer)) {
    if (0 != (infoFlags & kVTEncodeInfo_FrameDropped)) {
      [[FBAITKRuntime sharedRuntime] recordH264FrameEncodedBytes:0 dropped:1 isKeyframe:NO];
    }
    return;
  }
  @autoreleasepool {
    [server handleEncodedSampleBuffer:sampleBuffer flags:infoFlags ptsUs:ptsUs];
  }
}

@implementation FBAITKH264StreamServer

- (instancetype)init
{
  self = [super init];
  if (self) {
    _isStreaming = YES;
    _isEncodingFrame = NO;
    _isCaptureScheduled = NO;
    _targetMaxSize = 1080;
    _targetFps = 30;
    _targetBitrate = 4 * 1000 * 1000;
    _startMonotonicNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    _currentOrientation = 1;
    _clients = [NSMutableArray array];
    _clientStates = [NSMapTable mapTableWithKeyOptions:(NSPointerFunctionsOptions)(NSMapTableObjectPointerPersonality | NSMapTableStrongMemory)
                                          valueOptions:(NSPointerFunctionsOptions)NSMapTableStrongMemory];
    dispatch_queue_attr_t capAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    dispatch_queue_attr_t encAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    _captureQueue = dispatch_queue_create("com.aitk.wda.h264.capture", capAttr);
    _encodeQueue = dispatch_queue_create("com.aitk.wda.h264.encode", encAttr);
  }
  return self;
}

- (void)dealloc
{
  [self stopStreaming];
  [self destroyCompressionSession];
  if (NULL != _pixelBufferPool) {
    CVPixelBufferPoolRelease(_pixelBufferPool);
    _pixelBufferPool = NULL;
  }
}

- (void)destroyCompressionSession
{
  if (NULL != _compressionSession) {
    VTCompressionSessionCompleteFrames(_compressionSession, kCMTimeInvalid);
    VTCompressionSessionInvalidate(_compressionSession);
    CFRelease(_compressionSession);
    _compressionSession = NULL;
  }
  _encodedWidth = 0;
  _encodedHeight = 0;
}

- (BOOL)ensureCompressionSessionForWidth:(size_t)width height:(size_t)height
{
  if (NULL != _compressionSession && _encodedWidth == width && _encodedHeight == height) {
    return YES;
  }
  [self destroyCompressionSession];

  NSDictionary *encoderSpec = @{};
  NSDictionary *sourceAttrs = @{
    (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
    (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
    (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
  };
  VTCompressionSessionRef session = NULL;
  OSStatus status = VTCompressionSessionCreate(kCFAllocatorDefault,
                                               (int32_t)width,
                                               (int32_t)height,
                                               kCMVideoCodecType_H264,
                                               (__bridge CFDictionaryRef)encoderSpec,
                                               (__bridge CFDictionaryRef)sourceAttrs,
                                               NULL,
                                               FBAITKH264CompressionCallback,
                                               (__bridge void *)self,
                                               &session);
  if (noErr != status || NULL == session) {
    [FBLogger logFmt:@"AITK H264 failed to create VTCompressionSession: %d", (int)status];
    return NO;
  }

  VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
  VTSessionSetProperty(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
  VTSessionSetProperty(session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel);
  VTSessionSetProperty(session, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef)@(self.targetBitrate));
  NSUInteger gop = MAX((NSUInteger)30, self.targetFps * 2);
  VTSessionSetProperty(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef)@(gop));
  VTSessionSetProperty(session, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (__bridge CFNumberRef)@(2.0));
  VTSessionSetProperty(session, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef)@(self.targetFps));
  VTCompressionSessionPrepareToEncodeFrames(session);

  _compressionSession = session;
  _encodedWidth = width;
  _encodedHeight = height;
  self.lastConfigAnnexB = nil;
  self.forceNextKeyframe = YES;
  return YES;
}

- (void)updateStreamConfigWithMaxSize:(nullable NSNumber *)maxSize
                                  fps:(nullable NSNumber *)fps
                              bitrate:(nullable NSNumber *)bitrate
                              quality:(nullable NSNumber *)quality
                        forceKeyframe:(BOOL)forceKeyframe
{
  __weak typeof(self) weakSelf = self;
  dispatch_async(self.encodeQueue, ^{
    __strong typeof(weakSelf) strongSelf = weakSelf;
    if (nil == strongSelf) {
      return;
    }
    if (nil != maxSize && maxSize.integerValue >= 256) {
      strongSelf.targetMaxSize = (NSUInteger)MIN((NSInteger)4096, maxSize.integerValue);
    }
    if (nil != fps && fps.integerValue >= 1) {
      strongSelf.targetFps = (NSUInteger)MIN((NSInteger)60, fps.integerValue);
      if (NULL != strongSelf->_compressionSession) {
        VTSessionSetProperty(strongSelf->_compressionSession,
                             kVTCompressionPropertyKey_ExpectedFrameRate,
                             (__bridge CFNumberRef)@(strongSelf.targetFps));
      }
    }
    if (nil != bitrate && bitrate.integerValue >= 200000) {
      strongSelf.targetBitrate = (NSUInteger)MIN((NSInteger)25000000, bitrate.integerValue);
      if (NULL != strongSelf->_compressionSession) {
        VTSessionSetProperty(strongSelf->_compressionSession,
                             kVTCompressionPropertyKey_AverageBitRate,
                             (__bridge CFNumberRef)@(strongSelf.targetBitrate));
      }
    }
    if (forceKeyframe) {
      strongSelf.forceNextKeyframe = YES;
    }
  });
}

- (void)ensureCaptureLoopScheduled
{
  @synchronized (self.clients) {
    if (!self.isStreaming || 0 == self.clients.count || self.isCaptureScheduled) {
      return;
    }
    self.isCaptureScheduled = YES;
  }
  __weak typeof(self) weakSelf = self;
  dispatch_async(self.captureQueue, ^{
    [weakSelf captureStep];
  });
}

- (void)scheduleNextCaptureWithIntervalNs:(uint64_t)intervalNs startedNs:(uint64_t)startedNs
{
  @synchronized (self.clients) {
    if (!self.isStreaming || 0 == self.clients.count) {
      self.isCaptureScheduled = NO;
      return;
    }
  }
  uint64_t elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - startedNs;
  int64_t delta = (int64_t)intervalNs - (int64_t)elapsed;
  __weak typeof(self) weakSelf = self;
  if (delta > 0) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delta), self.captureQueue, ^{
      [weakSelf captureStep];
    });
  } else {
    dispatch_async(self.captureQueue, ^{
      [weakSelf captureStep];
    });
  }
}

- (void)captureStep
{
  if (!self.isStreaming) {
    return;
  }
  @synchronized (self.clients) {
    if (0 == self.clients.count) {
      self.isCaptureScheduled = NO;
      return;
    }
  }

  FBAITKRuntime *runtime = [FBAITKRuntime sharedRuntime];
  NSUInteger effectiveFps = [runtime effectiveMaxFpsForRequested:MAX((NSUInteger)1, MIN((NSUInteger)60, self.targetFps))];
  uint64_t intervalNs = (uint64_t)(1.0 / (double)effectiveFps * (double)NSEC_PER_SEC);
  uint64_t startedNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);

  if (self.isEncodingFrame) {
    [self scheduleNextCaptureWithIntervalNs:MIN(intervalNs, (uint64_t)(12ULL * NSEC_PER_MSEC)) startedNs:startedNs];
    return;
  }

  NSError *error = nil;
  XCUIScreen *screen = [FBScreen currentScreenWithError:&error];
  NSData *jpegData = nil == screen
    ? nil
    : [FBScreenshot takeInOriginalResolutionWithScreenID:screen.displayID
                                      compressionQuality:0.65
                                                     uti:UTTypeJPEG
                                                 timeout:FBAITKH264FrameTimeout
                                                   error:&error];
  if (nil == jpegData) {
    [FBLogger verboseLog:[NSString stringWithFormat:@"AITK H264 capture failed: %@", error.localizedDescription ?: @"unknown"]];
    self.consecutiveFailures++;
    NSUInteger shift = MIN(self.consecutiveFailures, (NSUInteger)4);
    NSTimeInterval backoff = MIN(8.0, 0.5 * (double)(1UL << shift));
    [self scheduleNextCaptureWithIntervalNs:(uint64_t)(backoff * (double)NSEC_PER_SEC) startedNs:startedNs];
    return;
  }
  self.consecutiveFailures = 0;

  uint64_t frameHash = [FBAITKFastImageProcessor fastContentHashForData:jpegData];
  uint64_t nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
  BOOL shouldForceKey = self.forceNextKeyframe;
  BOOL isDuplicateIdle = (0 != frameHash
                          && frameHash == self.lastScreenshotHash
                          && !shouldForceKey
                          && (nowNs - self.lastEncodedAtNs) < (uint64_t)(1500ULL * NSEC_PER_MSEC));
  if (isDuplicateIdle) {
    [self scheduleNextCaptureWithIntervalNs:intervalNs startedNs:startedNs];
    return;
  }
  self.lastScreenshotHash = frameHash;

  NSUInteger effectiveMaxPx = [runtime effectiveMaxPixelSizeForRequested:self.targetMaxSize];
  uint64_t ptsUs = (nowNs - self.startMonotonicNs) / 1000ULL;
  self.isEncodingFrame = YES;
  __weak typeof(self) weakSelf = self;
  dispatch_async(self.encodeQueue, ^{
    __strong typeof(weakSelf) strongSelf = weakSelf;
    if (nil == strongSelf) {
      return;
    }
    @try {
      if (!strongSelf.isStreaming) {
        return;
      }
      NSInteger exifOri = 1;
      CVPixelBufferRef pixelBuffer = [FBAITKFastImageProcessor createBGRA32PixelBufferFromImageData:jpegData
                                                                                             maxSize:effectiveMaxPx
                                                                                      fixOrientation:YES
                                                                                     pixelBufferPool:&strongSelf->_pixelBufferPool
                                                                                            outPoolW:&strongSelf->_poolWidth
                                                                                            outPoolH:&strongSelf->_poolHeight
                                                                                  outExifOrientation:&exifOri];
      if (NULL == pixelBuffer) {
        return;
      }
      strongSelf.currentOrientation = FBAITKExifToUIOrientation(exifOri);
      size_t w = CVPixelBufferGetWidth(pixelBuffer);
      size_t h = CVPixelBufferGetHeight(pixelBuffer);
      if (![strongSelf ensureCompressionSessionForWidth:w height:h]) {
        CVPixelBufferRelease(pixelBuffer);
        return;
      }

      NSDictionary *frameProps = nil;
      if (strongSelf.forceNextKeyframe) {
        strongSelf.forceNextKeyframe = NO;
        frameProps = @{ (__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES };
      }
      CMTime pts = CMTimeMake((int64_t)ptsUs, 1000000);
      CMTime duration = CMTimeMake(1, (int32_t)MAX((NSUInteger)1, effectiveFps));
      OSStatus encodeStatus = VTCompressionSessionEncodeFrame(
        strongSelf->_compressionSession,
        pixelBuffer,
        pts,
        duration,
        (__bridge CFDictionaryRef)frameProps,
        (void *)(uintptr_t)ptsUs,
        NULL);
      CVPixelBufferRelease(pixelBuffer);
      if (noErr == encodeStatus) {
        strongSelf.lastEncodedAtNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
      } else {
        [FBLogger logFmt:@"AITK H264 encode error: %d", (int)encodeStatus];
      }
    } @finally {
      strongSelf.isEncodingFrame = NO;
    }
  });

  [self scheduleNextCaptureWithIntervalNs:intervalNs startedNs:startedNs];
}

- (void)handleEncodedSampleBuffer:(CMSampleBufferRef)sampleBuffer
                            flags:(VTEncodeInfoFlags)infoFlags
                           ptsUs:(uint64_t)ptsUs
{
  (void)infoFlags;
  BOOL isKeyframe = YES;
  CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
  if (NULL != attachments && CFArrayGetCount(attachments) > 0) {
    CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    if (NULL != dict && CFDictionaryContainsKey(dict, kCMSampleAttachmentKey_NotSync)) {
      CFBooleanRef notSync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
      if (NULL != notSync) {
        isKeyframe = !CFBooleanGetValue(notSync);
      }
    }
  }

  static const uint8_t startCode[4] = { 0x00, 0x00, 0x00, 0x01 };
  NSData *configPacketData = nil;
  if (isKeyframe) {
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);
    if (NULL != format) {
      const uint8_t *sps = NULL;
      size_t spsSize = 0;
      const uint8_t *pps = NULL;
      size_t ppsSize = 0;
      OSStatus spsStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, &sps, &spsSize, NULL, NULL);
      OSStatus ppsStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 1, &pps, &ppsSize, NULL, NULL);
      if (noErr == spsStatus && noErr == ppsStatus && NULL != sps && NULL != pps) {
        NSMutableData *annexBConfig = [NSMutableData dataWithCapacity:8 + spsSize + ppsSize];
        [annexBConfig appendBytes:startCode length:4];
        [annexBConfig appendBytes:sps length:spsSize];
        [annexBConfig appendBytes:startCode length:4];
        [annexBConfig appendBytes:pps length:ppsSize];
        if (![annexBConfig isEqualToData:self.lastConfigAnnexB]) {
          self.lastConfigAnnexB = annexBConfig.copy;
        }
        configPacketData = FBAITKBuildWirePacket(FBAITKH264FlagConfig,
                                                 self.currentOrientation,
                                                 (uint16_t)_encodedWidth,
                                                 (uint16_t)_encodedHeight,
                                                 ptsUs,
                                                 annexBConfig);
      }
    }
  }

  CMBlockBufferRef blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer);
  if (NULL == blockBuffer) {
    return;
  }
  size_t totalLength = 0;
  char *rawPtr = NULL;
  OSStatus ptrStatus = CMBlockBufferGetDataPointer(blockBuffer, 0, NULL, &totalLength, &rawPtr);
  if (kCMBlockBufferNoErr != ptrStatus || NULL == rawPtr || totalLength < 5) {
    return;
  }

  NSMutableData *annexBFrame = [NSMutableData dataWithCapacity:totalLength + 32];
  size_t offset = 0;
  while (offset + 4 <= totalLength) {
    uint32_t nalLen = ((uint32_t)(uint8_t)rawPtr[offset] << 24)
      | ((uint32_t)(uint8_t)rawPtr[offset + 1] << 16)
      | ((uint32_t)(uint8_t)rawPtr[offset + 2] << 8)
      | (uint32_t)(uint8_t)rawPtr[offset + 3];
    offset += 4;
    if (0 == nalLen || offset + nalLen > totalLength) {
      break;
    }
    [annexBFrame appendBytes:startCode length:4];
    [annexBFrame appendBytes:(rawPtr + offset) length:nalLen];
    offset += nalLen;
  }
  if (0 == annexBFrame.length) {
    return;
  }

  NSData *videoPacketData = FBAITKBuildWirePacket(isKeyframe ? FBAITKH264FlagKeyframe : 0,
                                                  self.currentOrientation,
                                                  (uint16_t)_encodedWidth,
                                                  (uint16_t)_encodedHeight,
                                                  ptsUs,
                                                  annexBFrame);

  [self broadcastConfigPacket:configPacketData videoPacket:videoPacketData isKeyframe:isKeyframe payloadBytes:videoPacketData.length];
}

- (void)broadcastConfigPacket:(nullable NSData *)configPacketData
                  videoPacket:(NSData *)videoPacketData
                   isKeyframe:(BOOL)isKeyframe
                 payloadBytes:(NSUInteger)payloadBytes
{
  FBTCPSocket *socket = self.socket;
  if (nil == socket || !self.isStreaming) {
    return;
  }
  dispatch_data_t videoDispatch = dispatch_data_create(videoPacketData.bytes,
                                                       videoPacketData.length,
                                                       self.encodeQueue,
                                                       DISPATCH_DATA_DESTRUCTOR_DEFAULT);
  dispatch_data_t configDispatch = nil == configPacketData
    ? nil
    : dispatch_data_create(configPacketData.bytes,
                           configPacketData.length,
                           self.encodeQueue,
                           DISPATCH_DATA_DESTRUCTOR_DEFAULT);

  NSUInteger droppedInPass = 0;
  BOOL requestNextKeyframe = NO;
  @synchronized (self.clients) {
    for (nw_connection_t client in self.clients) {
      FBAITKH264ClientState *state = [self.clientStates objectForKey:client];
      if (nil == state) {
        continue;
      }
      if (!state.sentInitialConfig) {
        if (!isKeyframe) {
          requestNextKeyframe = YES;
          continue;
        }
        NSData *initCfg = configPacketData;
        if (nil == initCfg) {
          NSData *lastConfig = self.lastConfigAnnexB;
          if (nil != lastConfig) {
            initCfg = FBAITKBuildWirePacket(FBAITKH264FlagConfig,
                                            self.currentOrientation,
                                            (uint16_t)_encodedWidth,
                                            (uint16_t)_encodedHeight,
                                            0,
                                            lastConfig);
          }
        }
        if (nil != initCfg) {
          dispatch_data_t initCfgDispatch = dispatch_data_create(initCfg.bytes,
                                                                 initCfg.length,
                                                                 self.encodeQueue,
                                                                 DISPATCH_DATA_DESTRUCTOR_DEFAULT);
          [socket writeDispatchData:initCfgDispatch toClient:client completion:nil];
          state.sentInitialConfig = YES;
        }
      } else if (isKeyframe && nil != configDispatch) {
        [socket writeDispatchData:configDispatch toClient:client completion:nil];
      }

      if (state.pendingFrames >= FBAITKH264MaxPendingFramesPerClient) {
        droppedInPass++;
        state.needsKeyframe = YES;
        requestNextKeyframe = YES;
        continue;
      }
      if (state.needsKeyframe && !isKeyframe) {
        droppedInPass++;
        continue;
      }
      if (isKeyframe) {
        state.needsKeyframe = NO;
      }

      state.pendingFrames += 1;
      __weak typeof(self) weakSelf = self;
      [socket writeDispatchData:videoDispatch toClient:client completion:^(BOOL didSucceed) {
        (void)didSucceed;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (nil == strongSelf) {
          return;
        }
        @synchronized (strongSelf.clients) {
          FBAITKH264ClientState *cState = [strongSelf.clientStates objectForKey:client];
          if (nil != cState && cState.pendingFrames > 0) {
            cState.pendingFrames -= 1;
          }
        }
      }];
    }
    [FBAITKRuntime sharedRuntime].h264ClientsCount = self.clients.count;
  }
  if (requestNextKeyframe) {
    self.forceNextKeyframe = YES;
  }
  [[FBAITKRuntime sharedRuntime] recordH264FrameEncodedBytes:payloadBytes dropped:droppedInPass isKeyframe:isKeyframe];
}

#pragma mark - <FBTCPSocketDelegate>

- (void)didClientConnect:(nw_connection_t)newClient
{
  [FBLogger log:@"AITK H.264 stream client connected"];
}

- (void)client:(nw_connection_t)client didReceiveData:(NSData *)data
{
  @synchronized (self.clients) {
    FBAITKH264ClientState *existing = [self.clientStates objectForKey:client];
    if (nil != existing && existing.handshakeCompleted) {
      return;
    }
  }

  NSString *rawReq = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
  NSRange lineEnd = [rawReq rangeOfString:@"\r\n"];
  NSString *firstLine = (NSNotFound != lineEnd.location) ? [rawReq substringToIndex:lineEnd.location] : rawReq;
  NSArray<NSString *> *parts = [firstLine componentsSeparatedByString:@" "];
  if (parts.count >= 2) {
    NSURLComponents *comps = [NSURLComponents componentsWithString:parts[1]];
    NSNumber *maxSize = nil;
    NSNumber *fps = nil;
    NSNumber *bitrate = nil;
    for (NSURLQueryItem *item in comps.queryItems) {
      if ([item.name isEqualToString:@"maxSize"] && item.value.length > 0) {
        maxSize = @(item.value.integerValue);
      } else if ([item.name isEqualToString:@"fps"] && item.value.length > 0) {
        fps = @(item.value.integerValue);
      } else if ([item.name isEqualToString:@"bitrate"] && item.value.length > 0) {
        bitrate = @(item.value.integerValue);
      }
    }
    [self updateStreamConfigWithMaxSize:maxSize fps:fps bitrate:bitrate quality:nil forceKeyframe:YES];
  }

  NSString *headers = @"HTTP/1.1 200 OK\r\n"
    "Server: WDA AITK H264\r\n"
    "Connection: close\r\n"
    "Cache-Control: no-cache, private\r\n"
    "X-AITK-Video-Protocol: 1\r\n"
    "X-AITK-Codec: h264\r\n"
    "Content-Type: application/octet-stream\r\n\r\n";
  NSData *headerData = [headers dataUsingEncoding:NSUTF8StringEncoding];
  if (nil != headerData) {
    [self.socket writeData:headerData toClient:client];
  }

  FBAITKH264ClientState *state = [FBAITKH264ClientState new];
  state.handshakeCompleted = YES;
  state.sentInitialConfig = NO;
  state.needsKeyframe = YES;
  @synchronized (self.clients) {
    [self.clients addObject:client];
    [self.clientStates setObject:state forKey:client];
    [FBAITKRuntime sharedRuntime].h264ClientsCount = self.clients.count;
  }
  self.forceNextKeyframe = YES;
  [self ensureCaptureLoopScheduled];
}

- (void)didClientDisconnect:(nw_connection_t)client
{
  @synchronized (self.clients) {
    [self.clients removeObject:client];
    [self.clientStates removeObjectForKey:client];
    [FBAITKRuntime sharedRuntime].h264ClientsCount = self.clients.count;
  }
  nw_connection_cancel(client);
  [FBLogger log:@"Disconnected AITK H.264 stream client"];
}

- (void)stopStreaming
{
  self.isStreaming = NO;
  @synchronized (self.clients) {
    self.isCaptureScheduled = NO;
    NSArray<nw_connection_t> *copyClients = self.clients.copy;
    [self.clients removeAllObjects];
    [self.clientStates removeAllObjects];
    [FBAITKRuntime sharedRuntime].h264ClientsCount = 0;
    for (nw_connection_t client in copyClients) {
      nw_connection_cancel(client);
    }
  }
}

@end

#endif
