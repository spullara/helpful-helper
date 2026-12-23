#import <AVFAudio/AVFAudio.h>

NS_ASSUME_NONNULL_BEGIN

@interface PlayerNodeStarter : NSObject
/// AVAudioPlayerNode raises an exception that Swift cannot catch. Returns the reason, or nil on success.
+ (nullable NSString *)start:(AVAudioPlayerNode *)node;
@end

NS_ASSUME_NONNULL_END
