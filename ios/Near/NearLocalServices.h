#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// 首配在普通 Bonjour 接口上发布并回查。已配对后的端口查询只取 LocalOnly。
@interface NearLocalServices : NSObject
@property(nonatomic, readonly) BOOL published;
@property(nonatomic, readonly) BOOL discovered;
@property(nonatomic, readonly) int32_t failure;
@property(nonatomic, readonly) int32_t port; // 0 等待，-1 多个候选
@property(nonatomic, readonly) BOOL policyDenied;
- (void)publish:(NSString *)name port:(uint16_t)port txt:(NSData *)txt;
- (void)browse;
- (void)stop;
@end
NS_ASSUME_NONNULL_END
