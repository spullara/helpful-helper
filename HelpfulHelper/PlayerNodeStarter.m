#import "PlayerNodeStarter.h"

@implementation PlayerNodeStarter

+ (nullable NSString *)start:(AVAudioPlayerNode *)node {
    @try {
        [node play];
        return nil;
    } @catch (NSException *exception) {
        return exception.reason ?: exception.name;
    }
}

@end
