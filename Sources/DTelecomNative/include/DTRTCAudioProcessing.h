#import <Foundation/Foundation.h>
#import <LiveKitWebRTC/RTCAudioCustomProcessingDelegate.h>
#import <LiveKitWebRTC/RTCDefaultAudioProcessingModule.h>
NS_ASSUME_NONNULL_BEGIN
@interface DTRTCAudioProcessing : NSObject
@property(class, nonatomic, readonly) DTRTCAudioProcessing *shared;
@property(nonatomic, readonly) LKRTCDefaultAudioProcessingModule *module;
- (void)setProcessor:(nullable id<LKRTCAudioCustomProcessingDelegate>)processor;
@end
NS_ASSUME_NONNULL_END
