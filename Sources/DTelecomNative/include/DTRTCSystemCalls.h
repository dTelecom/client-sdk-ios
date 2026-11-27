#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Posted on the main queue after a native action is saved. userInfo contains the pending action.
FOUNDATION_EXPORT NSNotificationName const DTRTCSystemCallDidReceiveActionNotification;

/// Report a validated app invitation on the main queue from the native PushKit delegate.
NS_SWIFT_UI_ACTOR
@interface DTRTCSystemCalls : NSObject
+ (void)reportIncoming:(NSUUID *)callID
               handle:(NSString *)handle
          displayName:(NSString *)displayName
                video:(BOOL)video
           completion:(void (^)(NSError *_Nullable))completion;
+ (void)reportRemoteEnd:(NSUUID *)callID;
@property(class, nonatomic, readonly, nullable) NSUUID *currentCallID;
@property(class, nonatomic, readonly) NSArray<NSDictionary<NSString *, id> *> *pendingActions;
+ (void)acknowledge:(NSString *)eventID;
+ (void)outgoing:(NSUUID *)uuid handle:(NSString *)handle displayName:(NSString *)name
           video:(BOOL)video completion:(void (^)(NSError *_Nullable))completion;
+ (void)connected:(NSUUID *)uuid completion:(void (^)(NSError *_Nullable))completion;
+ (void)answer:(NSUUID *)uuid completion:(void (^)(NSError *_Nullable))completion;
+ (void)end:(NSUUID *)uuid completion:(void (^)(NSError *_Nullable))completion;
+ (void)setMuted:(BOOL)muted callID:(NSUUID *)uuid completion:(void (^)(NSError *_Nullable))completion;
@end
NS_ASSUME_NONNULL_END
