#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface NearWhisper : NSObject
@property (atomic) BOOL cancelled;
@property (nonatomic, readonly, nullable) NSString *failure;
- (nullable NSString *)decode:(NSData *)pcm model:(NSString *)path NS_SWIFT_NAME(decode(_:model:));
@end
NS_ASSUME_NONNULL_END
