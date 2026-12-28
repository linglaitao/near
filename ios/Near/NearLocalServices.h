#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// DNS-SD 的 LocalOnly 接口不依赖 en0，也不向网络广播本机配对信息。
@interface NearLocalServices : NSObject
@property(nonatomic, readonly) BOOL published;
@property(nonatomic, readonly) int32_t failure;
@property(nonatomic, readonly) int32_t port; // 0 等待，-1 多个候选
@property(nonatomic, readonly) BOOL policyDenied;
- (void)publish:(NSString *)name port:(uint16_t)port txt:(NSData *)txt;
- (void)browse;
- (void)stop;
@end
NS_ASSUME_NONNULL_END
