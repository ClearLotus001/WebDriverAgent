/**
 * Copyright (c) 2015-present, Facebook, Inc.
 * All rights reserved.
 *
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "FBImageProcessor.h"

#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
@import UniformTypeIdentifiers;

#import "FBConfiguration.h"
#import "FBErrorBuilder.h"
#import "FBImageUtils.h"
#import "FBLogger.h"

const CGFloat FBMinScalingFactor = 0.01f;
const CGFloat FBMaxScalingFactor = 1.0f;
const CGFloat FBMinCompressionQuality = 0.0f;
const CGFloat FBMaxCompressionQuality = 1.0f;

#if !TARGET_OS_WATCH
static CGImageRef _Nullable FBCreateRotatedCGImage(CGImageRef cgImage,
                                                   NSInteger uiOrientation) CF_RETURNS_RETAINED;
#endif

@interface FBImageProcessor ()

@property (nonatomic) NSData *nextImage;
@property (nonatomic, copy, nullable) void (^latestCompletionHandler)(NSData *);
@property (nonatomic, readonly) NSLock *nextImageLock;
@property (nonatomic, readonly) dispatch_queue_t scalingQueue;
@property (atomic, assign) BOOL isScalingScheduled;

@end

@implementation FBImageProcessor

- (id)init
{
  self = [super init];
  if (self) {
    _nextImageLock = [[NSLock alloc] init];
    _latestCompletionHandler = nil;
    _scalingQueue = dispatch_queue_create("image.scaling.queue", NULL);
    _isScalingScheduled = NO;
  }
  return self;
}

- (void)submitImageData:(NSData *)image
          scalingFactor:(CGFloat)scalingFactor
      completionHandler:(void (^)(NSData *))completionHandler
{
  [self.nextImageLock lock];
  if (self.nextImage != nil) {
    [FBLogger verboseLog:@"Discarding stale MJPEG screenshot"];
  }
  self.nextImage = image;
  // Latest-frame-wins: keep only the newest handler so slow scaling never fans out identical
  // frames to multiple buffered callbacks.
  self.latestCompletionHandler = [completionHandler copy];
  BOOL shouldSchedule = !self.isScalingScheduled;
  if (shouldSchedule) {
    self.isScalingScheduled = YES;
  }
  [self.nextImageLock unlock];
  if (!shouldSchedule) {
    return;
  }

  dispatch_async(self.scalingQueue, ^{
    while (YES) {
      @autoreleasepool {
        [self.nextImageLock lock];
        NSData *nextImageData = self.nextImage;
        self.nextImage = nil;
        void (^handler)(NSData *) = self.latestCompletionHandler;
        self.latestCompletionHandler = nil;
        if (nextImageData == nil || handler == nil) {
          self.isScalingScheduled = NO;
          [self.nextImageLock unlock];
          return;
        }
        [self.nextImageLock unlock];

        CGFloat recompressionQuality = MAX((CGFloat)0.05,
                                           MIN(FBMaxCompressionQuality, (CGFloat)((double)FBConfiguration.sharedInstance.mjpegServerScreenshotQuality / 100.0)));
        NSData *thumbnailData = [self.class fixedImageDataWithImageData:nextImageData
                                                          scalingFactor:scalingFactor
                                                                    uti:UTTypeJPEG
                                                     compressionQuality:recompressionQuality
        // iOS always returns screenshots in portrait orientation, but puts the real value into the metadata
        // Use it with care. See https://github.com/appium/WebDriverAgent/pull/812
                                                         fixOrientation:FBConfiguration.sharedInstance.mjpegShouldFixOrientation
                                                     desiredOrientation:nil];
        NSData *processedImageData = thumbnailData ?: nextImageData;
        handler(processedImageData);
      }
    }
  });
}

#if !TARGET_OS_WATCH
static CGImageRef _Nullable FBCreateRotatedCGImage(CGImageRef cgImage,
                                                   NSInteger uiOrientation)
{
  size_t srcWidth = CGImageGetWidth(cgImage);
  size_t srcHeight = CGImageGetHeight(cgImage);
  if (0 == srcWidth || 0 == srcHeight) {
    return NULL;
  }

  // UIImageOrientation values: 0=Up, 1=Down, 2=Left, 3=Right
  BOOL swapAxes = (2 == uiOrientation || 3 == uiOrientation);
  size_t dstWidth = swapAxes ? srcHeight : srcWidth;
  size_t dstHeight = swapAxes ? srcWidth : srcHeight;
  CGColorSpaceRef colorSpace = CGImageGetColorSpace(cgImage);
  CGColorSpaceRef fallbackSpace = NULL;
  if (NULL == colorSpace) {
    fallbackSpace = CGColorSpaceCreateDeviceRGB();
    colorSpace = fallbackSpace;
  }
  uint32_t bitmapInfo = (uint32_t)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
  CGContextRef ctx = CGBitmapContextCreate(NULL, dstWidth, dstHeight, 8, dstWidth * 4, colorSpace, bitmapInfo);
  if (NULL != fallbackSpace) {
    CGColorSpaceRelease(fallbackSpace);
  }
  if (NULL == ctx) {
    return NULL;
  }
  CGAffineTransform transform = CGAffineTransformIdentity;
  if (1 == uiOrientation) {
    transform = CGAffineTransformTranslate(transform, (CGFloat)dstWidth, (CGFloat)dstHeight);
    transform = CGAffineTransformRotate(transform, (CGFloat)M_PI);
  } else if (2 == uiOrientation) {
    transform = CGAffineTransformTranslate(transform, 0.0, (CGFloat)dstHeight);
    transform = CGAffineTransformRotate(transform, (CGFloat)(-M_PI_2));
  } else if (3 == uiOrientation) {
    transform = CGAffineTransformTranslate(transform, (CGFloat)dstWidth, 0.0);
    transform = CGAffineTransformRotate(transform, (CGFloat)M_PI_2);
  }
  CGContextConcatCTM(ctx, transform);
  CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, (CGFloat)srcWidth, (CGFloat)srcHeight), cgImage);
  CGImageRef rotated = CGBitmapContextCreateImage(ctx);
  CGContextRelease(ctx);
  return rotated;
}
#endif

+ (nullable NSData *)fixedImageDataWithImageData:(NSData *)imageData
                                   scalingFactor:(CGFloat)scalingFactor
                                             uti:(UTType *)uti
                              compressionQuality:(CGFloat)compressionQuality
                                  fixOrientation:(BOOL)fixOrientation
                              desiredOrientation:(nullable NSNumber *)orientation
{
  scalingFactor = MAX(FBMinScalingFactor, MIN(FBMaxScalingFactor, scalingFactor));
  @autoreleasepool {
#if TARGET_OS_WATCH
    // UIGraphicsImageRenderer is unavailable and the watch screen doesn't rotate, so skip both.
    return [uti conformsToType:UTTypePNG] ? FBToPngData(imageData) : FBToJpegData(imageData, compressionQuality);
#else
    BOOL usesScaling = scalingFactor > 0.0 && scalingFactor < FBMaxScalingFactor;
    BOOL wantsPng = [uti conformsToType:UTTypePNG];
    BOOL sourceMatchesTarget = wantsPng ? FBIsPngImage(imageData) : FBIsJpegImage(imageData);

    if (!usesScaling && !fixOrientation && sourceMatchesTarget) {
      return imageData;
    }

    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)imageData, NULL);
    if (NULL == source || 0 == CGImageSourceGetCount(source)) {
      if (NULL != source) {
        CFRelease(source);
      }
      return wantsPng ? FBToPngData(imageData) : FBToJpegData(imageData, compressionQuality);
    }

    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
    CGFloat pixelWidth = 0.0;
    CGFloat pixelHeight = 0.0;
    NSInteger exifOrientation = 1;
    if (NULL != props) {
      CFTypeRef widthVal = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
      CFTypeRef heightVal = CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
      CFTypeRef oriVal = CFDictionaryGetValue(props, kCGImagePropertyOrientation);
      if (NULL != widthVal && CFGetTypeID(widthVal) == CFNumberGetTypeID()) {
        double w = 0.0;
        CFNumberGetValue((CFNumberRef)widthVal, kCFNumberDoubleType, &w);
        pixelWidth = (CGFloat)w;
      }
      if (NULL != heightVal && CFGetTypeID(heightVal) == CFNumberGetTypeID()) {
        double h = 0.0;
        CFNumberGetValue((CFNumberRef)heightVal, kCFNumberDoubleType, &h);
        pixelHeight = (CGFloat)h;
      }
      if (NULL != oriVal && CFGetTypeID(oriVal) == CFNumberGetTypeID()) {
        long long o = 1;
        CFNumberGetValue((CFNumberRef)oriVal, kCFNumberLongLongType, &o);
        exifOrientation = (NSInteger)o;
      }
      CFRelease(props);
    }

    // Fast path: upright source already encoded in the requested format with no downscale.
    if (!usesScaling
        && sourceMatchesTarget
        && (!fixOrientation || (1 == exifOrientation && (nil == orientation || 0 == orientation.integerValue)))) {
      CFRelease(source);
      return imageData;
    }

    BOOL applyExifTransform = fixOrientation && (nil == orientation);
    CGFloat maxDim = MAX(pixelWidth, pixelHeight);
    CGImageRef cgImage = NULL;
    if (usesScaling && maxDim > 0.0) {
      CGFloat targetMaxPixel = MAX(1.0, floor(maxDim * scalingFactor));
      NSDictionary *thumbOptions = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(targetMaxPixel),
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @(applyExifTransform),
      };
      cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)thumbOptions);
    } else if (applyExifTransform && exifOrientation > 1 && maxDim > 0.0) {
      NSDictionary *orientOptions = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxDim),
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
      };
      cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)orientOptions);
    } else {
      NSDictionary *decodeOptions = @{
        (__bridge NSString *)kCGImageSourceShouldCache: @NO,
      };
      cgImage = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)decodeOptions);
    }
    CFRelease(source);

    if (NULL == cgImage) {
      return wantsPng ? FBToPngData(imageData) : FBToJpegData(imageData, compressionQuality);
    }

    if (fixOrientation && nil != orientation && 0 != orientation.integerValue) {
      CGImageRef rotated = FBCreateRotatedCGImage(cgImage, orientation.integerValue);
      if (NULL != rotated) {
        CGImageRelease(cgImage);
        cgImage = rotated;
      }
    }

    NSMutableData *outputData = [NSMutableData data];
    CFStringRef destType = (__bridge CFStringRef)uti.identifier;
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)outputData, destType, 1, NULL);
    if (NULL == destination) {
      CGImageRelease(cgImage);
      return wantsPng ? FBToPngData(imageData) : FBToJpegData(imageData, compressionQuality);
    }
    NSDictionary *encodeProps = wantsPng
      ? @{}
      : @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(compressionQuality) };
    CGImageDestinationAddImage(destination, cgImage, (__bridge CFDictionaryRef)encodeProps);
    BOOL finalized = (BOOL)CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(cgImage);
    return finalized ? outputData.copy : nil;
#endif
  }
}

- (nullable NSData *)scaledImageWithData:(NSData *)imageData
                                     uti:(UTType *)uti
                           scalingFactor:(CGFloat)scalingFactor
                      compressionQuality:(CGFloat)compressionQuality
                                   error:(NSError **)error
{
  NSNumber *orientation = nil;
#if !TARGET_OS_TV && !TARGET_OS_WATCH
  if (FBConfiguration.sharedInstance.screenshotOrientation == UIInterfaceOrientationPortrait) {
    orientation = @(UIImageOrientationUp);
  } else if (FBConfiguration.sharedInstance.screenshotOrientation == UIInterfaceOrientationPortraitUpsideDown) {
    orientation = @(UIImageOrientationDown);
  } else if (FBConfiguration.sharedInstance.screenshotOrientation == UIInterfaceOrientationLandscapeLeft) {
    orientation = @(UIImageOrientationRight);
  } else if (FBConfiguration.sharedInstance.screenshotOrientation == UIInterfaceOrientationLandscapeRight) {
    orientation = @(UIImageOrientationLeft);
  }
#endif
  NSData *resultData = [self.class fixedImageDataWithImageData:imageData
                                                 scalingFactor:scalingFactor
                                                           uti:uti
                                            compressionQuality:compressionQuality
                                                fixOrientation:YES
                                            desiredOrientation:orientation];
  return resultData ?: imageData;
}

@end
