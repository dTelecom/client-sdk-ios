// Adapted from the dTelecom React Native SDK v2.1.0. See NOTICE.
#import "DTRTCAudioProcessing.h"

#import <LiveKitWebRTC/RTCDefaultAudioProcessingModule.h>

@interface DTRTCAudioProcessing () <LKRTCAudioCustomProcessingDelegate>
@end

@implementation DTRTCAudioProcessing {
    LKRTCDefaultAudioProcessingModule *_module;
    id<LKRTCAudioCustomProcessingDelegate> _processor;
    size_t _sampleRate;
    size_t _channels;
}

+ (instancetype)shared {
    static DTRTCAudioProcessing *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [self new]; });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _module = [[LKRTCDefaultAudioProcessingModule alloc] init];
        _module.capturePostProcessingDelegate = self;
    }
    return self;
}

- (LKRTCDefaultAudioProcessingModule *)module { return _module; }

- (void)setProcessor:(id<LKRTCAudioCustomProcessingDelegate>)processor {
    @synchronized (self) {
        if (processor == _processor) return;
        if (_sampleRate) [_processor audioProcessingRelease];
        _processor = processor;
        if (_sampleRate) [_processor audioProcessingInitializeWithSampleRate:_sampleRate channels:_channels];
    }
}

- (void)audioProcessingInitializeWithSampleRate:(size_t)sampleRate channels:(size_t)channels {
    @synchronized (self) {
        _sampleRate = sampleRate;
        _channels = channels;
        [_processor audioProcessingInitializeWithSampleRate:sampleRate channels:channels];
    }
}

- (void)audioProcessingProcess:(LKRTCAudioBuffer *)audioBuffer {
    @synchronized (self) {
        [_processor audioProcessingProcess:audioBuffer];
    }
}

- (void)audioProcessingRelease {
    @synchronized (self) {
        if (_sampleRate) [_processor audioProcessingRelease];
        _sampleRate = 0;
        _channels = 0;
    }
}
@end
