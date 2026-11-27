#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface GTFastTouchServer : NSObject

+ (instancetype)sharedServer;
- (void)startOnPort:(uint16_t)port;
- (void)stop;

@end

NS_ASSUME_NONNULL_END
