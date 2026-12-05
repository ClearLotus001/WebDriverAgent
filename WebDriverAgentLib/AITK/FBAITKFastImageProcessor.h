/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
@class UTType;

NS_ASSUME_NONNULL_BEGIN

/** Pure ImageIO + CoreGraphics + CoreVideo image processor (safe on any background queue, zero UIKit). */
@interface FBAITKFastImageProcessor : NSObject

/**
 Transforms encoded screenshot bytes (downscales and/or applies EXIF/target orientation) into `targetUTI`.
 Zero-copy passthrough when no scaling/rotation is needed and source already matches `targetUTI`.
 */
+ (nullable NSData *)processedImageDataFromData:(NSData *)imageData
                                      targetUTI:(UTType *)targetUTI
                                        maxSize:(NSUInteger)maxSize
                             compressionQuality:(CGFloat)compressionQuality
                                 fixOrientation:(BOOL)fixOrientation
                                       outWidth:(nullable size_t *)outWidth
                                      outHeight:(nullable size_t *)outHeight
                             outExifOrientation:(nullable NSInteger *)outExifOrientation;

/**
 Decodes & downscales an image directly into a reusable 32BGRA CVPixelBuffer (even-aligned dimensions)
 ready for VideoToolbox hardware encoding. Caller owns the returned CVPixelBufferRef and must CVPixelBufferRelease it.
 */
+ (nullable CVPixelBufferRef)createBGRA32PixelBufferFromImageData:(NSData *)imageData
                                                          maxSize:(NSUInteger)maxSize
                                                   fixOrientation:(BOOL)fixOrientation
                                                   pixelBufferPool:(CVPixelBufferPoolRef _Nullable * _Nonnull)poolRef
                                                       outPoolW:(size_t *)outPoolW
                                                       outPoolH:(size_t *)outPoolH
                                              outExifOrientation:(nullable NSInteger *)outExifOrientation CF_RETURNS_RETAINED;

/** Fast sparse FNV-1a 64-bit digest for duplicate/idle frame detection without full buffer hash cost. */
+ (uint64_t)fastContentHashForData:(NSData *)data;

@end

NS_ASSUME_NONNULL_END
