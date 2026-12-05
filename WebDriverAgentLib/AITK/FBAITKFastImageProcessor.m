/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import "FBAITKFastImageProcessor.h"

#import <ImageIO/ImageIO.h>
@import UniformTypeIdentifiers;

#import "FBImageUtils.h"

static void FBAITKReadSourceMetadata(CGImageSourceRef source,
                                     size_t *outWidth,
                                     size_t *outHeight,
                                     NSInteger *outExifOrientation)
{
  *outWidth = 0;
  *outHeight = 0;
  *outExifOrientation = 1;
  CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
  if (NULL == props) {
    return;
  }
  CFTypeRef widthVal = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
  CFTypeRef heightVal = CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
  CFTypeRef oriVal = CFDictionaryGetValue(props, kCGImagePropertyOrientation);
  if (NULL != widthVal && CFGetTypeID(widthVal) == CFNumberGetTypeID()) {
    long long w = 0;
    CFNumberGetValue((CFNumberRef)widthVal, kCFNumberLongLongType, &w);
    if (w > 0) {
      *outWidth = (size_t)w;
    }
  }
  if (NULL != heightVal && CFGetTypeID(heightVal) == CFNumberGetTypeID()) {
    long long h = 0;
    CFNumberGetValue((CFNumberRef)heightVal, kCFNumberLongLongType, &h);
    if (h > 0) {
      *outHeight = (size_t)h;
    }
  }
  if (NULL != oriVal && CFGetTypeID(oriVal) == CFNumberGetTypeID()) {
    long long o = 1;
    CFNumberGetValue((CFNumberRef)oriVal, kCFNumberLongLongType, &o);
    if (o >= 1 && o <= 8) {
      *outExifOrientation = (NSInteger)o;
    }
  }
  CFRelease(props);
}

static CGImageRef _Nullable FBAITKCreateDecodedCGImage(CGImageSourceRef source,
                                                         size_t srcW,
                                                         size_t srcH,
                                                         NSUInteger maxSize,
                                                         BOOL fixOrientation,
                                                         NSInteger exifOrientation) CF_RETURNS_RETAINED;

static CGImageRef _Nullable FBAITKCreateDecodedCGImage(CGImageSourceRef source,
                                                         size_t srcW,
                                                         size_t srcH,
                                                         NSUInteger maxSize,
                                                         BOOL fixOrientation,
                                                         NSInteger exifOrientation)
{
  size_t maxDim = MAX(srcW, srcH);
  BOOL needsScale = (maxSize > 0 && maxDim > maxSize);
  BOOL needsRotate = (fixOrientation && exifOrientation > 1);
  if (needsScale || needsRotate) {
    NSUInteger targetMax = needsScale ? maxSize : (NSUInteger)MAX(maxDim, (size_t)1);
    NSDictionary *options = @{
      (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
      (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
      (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(targetMax),
      (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @(fixOrientation),
    };
    return CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
  }
  NSDictionary *options = @{
    (__bridge NSString *)kCGImageSourceShouldCache: @NO,
  };
  return CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
}

@implementation FBAITKFastImageProcessor

+ (nullable NSData *)processedImageDataFromData:(NSData *)imageData
                                      targetUTI:(UTType *)targetUTI
                                        maxSize:(NSUInteger)maxSize
                             compressionQuality:(CGFloat)compressionQuality
                                 fixOrientation:(BOOL)fixOrientation
                                       outWidth:(nullable size_t *)outWidth
                                      outHeight:(nullable size_t *)outHeight
                             outExifOrientation:(nullable NSInteger *)outExifOrientation
{
  @autoreleasepool {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)imageData, NULL);
    if (NULL == source || 0 == CGImageSourceGetCount(source)) {
      if (NULL != source) {
        CFRelease(source);
      }
      return nil;
    }

    size_t srcW = 0;
    size_t srcH = 0;
    NSInteger exifOri = 1;
    FBAITKReadSourceMetadata(source, &srcW, &srcH, &exifOri);
    if (NULL != outExifOrientation) {
      *outExifOrientation = exifOri;
    }

    BOOL wantsPng = [targetUTI conformsToType:UTTypePNG];
    BOOL sourceMatches = wantsPng ? FBIsPngImage(imageData) : FBIsJpegImage(imageData);
    size_t maxDim = MAX(srcW, srcH);
    BOOL needsScale = (maxSize > 0 && maxDim > maxSize);
    BOOL needsRotate = (fixOrientation && exifOri > 1);

    if (sourceMatches && !needsScale && !needsRotate) {
      CFRelease(source);
      BOOL swapsAxes = (exifOri >= 5 && exifOri <= 8);
      if (NULL != outWidth) {
        *outWidth = swapsAxes ? srcH : srcW;
      }
      if (NULL != outHeight) {
        *outHeight = swapsAxes ? srcW : srcH;
      }
      return imageData;
    }

    CGImageRef cgImage = FBAITKCreateDecodedCGImage(source, srcW, srcH, maxSize, fixOrientation, exifOri);
    CFRelease(source);
    if (NULL == cgImage) {
      return nil;
    }

    if (NULL != outWidth) {
      *outWidth = CGImageGetWidth(cgImage);
    }
    if (NULL != outHeight) {
      *outHeight = CGImageGetHeight(cgImage);
    }

    NSMutableData *outData = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData(
      (__bridge CFMutableDataRef)outData,
      (__bridge CFStringRef)targetUTI.identifier,
      1,
      NULL);
    if (NULL == dest) {
      CGImageRelease(cgImage);
      return nil;
    }
    CGFloat clampedQuality = MAX(0.05, MIN(1.0, compressionQuality));
    NSDictionary *props = wantsPng
      ? @{}
      : @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(clampedQuality) };
    CGImageDestinationAddImage(dest, cgImage, (__bridge CFDictionaryRef)props);
    BOOL ok = (BOOL)CGImageDestinationFinalize(dest);
    CFRelease(dest);
    CGImageRelease(cgImage);
    return ok ? outData.copy : nil;
  }
}

+ (nullable CVPixelBufferRef)createBGRA32PixelBufferFromImageData:(NSData *)imageData
                                                          maxSize:(NSUInteger)maxSize
                                                   fixOrientation:(BOOL)fixOrientation
                                                   pixelBufferPool:(CVPixelBufferPoolRef _Nullable * _Nonnull)poolRef
                                                       outPoolW:(size_t *)outPoolW
                                                       outPoolH:(size_t *)outPoolH
                                              outExifOrientation:(nullable NSInteger *)outExifOrientation
{
  @autoreleasepool {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)imageData, NULL);
    if (NULL == source || 0 == CGImageSourceGetCount(source)) {
      if (NULL != source) {
        CFRelease(source);
      }
      return NULL;
    }
    size_t srcW = 0;
    size_t srcH = 0;
    NSInteger exifOri = 1;
    FBAITKReadSourceMetadata(source, &srcW, &srcH, &exifOri);
    if (NULL != outExifOrientation) {
      *outExifOrientation = exifOri;
    }

    CGImageRef cgImage = FBAITKCreateDecodedCGImage(source, srcW, srcH, maxSize, fixOrientation, exifOri);
    CFRelease(source);
    if (NULL == cgImage) {
      return NULL;
    }

    size_t imgW = CGImageGetWidth(cgImage);
    size_t imgH = CGImageGetHeight(cgImage);
    size_t alignedW = imgW & ~(size_t)1;
    size_t alignedH = imgH & ~(size_t)1;
    if (alignedW < 2 || alignedH < 2) {
      CGImageRelease(cgImage);
      return NULL;
    }

    if (NULL == *poolRef || *outPoolW != alignedW || *outPoolH != alignedH) {
      if (NULL != *poolRef) {
        CVPixelBufferPoolRelease(*poolRef);
        *poolRef = NULL;
      }
      NSDictionary *poolAttrs = @{
        (__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @3,
      };
      NSDictionary *pbAttrs = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(alignedW),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(alignedH),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
      };
      CVReturn poolStatus = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                    (__bridge CFDictionaryRef)poolAttrs,
                                                    (__bridge CFDictionaryRef)pbAttrs,
                                                    poolRef);
      if (kCVReturnSuccess != poolStatus || NULL == *poolRef) {
        CGImageRelease(cgImage);
        return NULL;
      }
      *outPoolW = alignedW;
      *outPoolH = alignedH;
    }

    CVPixelBufferRef pixelBuffer = NULL;
    CVReturn bufStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, *poolRef, &pixelBuffer);
    if (kCVReturnSuccess != bufStatus || NULL == pixelBuffer) {
      if (NULL != pixelBuffer) {
        CVPixelBufferRelease(pixelBuffer);
      }
      CGImageRelease(cgImage);
      return NULL;
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, (CVPixelBufferLockFlags)0);
    void *baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);
    CGColorSpaceRef rgbSpace = CGColorSpaceCreateDeviceRGB();
    uint32_t bitmapInfo = (uint32_t)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    if (NULL != baseAddress && NULL != rgbSpace) {
      CGContextRef ctx = CGBitmapContextCreate(baseAddress, alignedW, alignedH, 8, bytesPerRow, rgbSpace, bitmapInfo);
      if (NULL != ctx) {
        CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, (CGFloat)alignedW, (CGFloat)alignedH), cgImage);
        CGContextRelease(ctx);
      }
    }
    if (NULL != rgbSpace) {
      CGColorSpaceRelease(rgbSpace);
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, (CVPixelBufferLockFlags)0);
    CGImageRelease(cgImage);
    return pixelBuffer;
  }
}

+ (uint64_t)fastContentHashForData:(NSData *)data
{
  NSUInteger len = data.length;
  const uint8_t *bytes = (const uint8_t *)data.bytes;
  if (0 == len || NULL == bytes) {
    return 0;
  }
  uint64_t hash = 14695981039346656037ULL;
  // Incorporate length + ~128 evenly spaced samples for sub-microsecond frame dedup.
  hash ^= (uint64_t)len;
  hash *= 1099511628211ULL;
  NSUInteger step = MAX((NSUInteger)1, len / 128);
  for (NSUInteger i = 0; i < len; i += step) {
    hash ^= (uint64_t)bytes[i];
    hash *= 1099511628211ULL;
  }
  hash ^= (uint64_t)bytes[len - 1];
  hash *= 1099511628211ULL;
  return hash;
}

@end
