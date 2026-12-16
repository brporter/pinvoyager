#import <AuthenticationServices/AuthenticationServices.h>
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>

NS_ASSUME_NONNULL_BEGIN
void DeliverPhoto(id<AVCapturePhotoCaptureDelegate> delegate, NSData *bytes);
void DeliverPassword(id<ASAuthorizationControllerDelegate> delegate, ASAuthorizationController *controller);
void PresentNotification(id<UNUserNotificationCenterDelegate> delegate,
                         void (^completion)(UNNotificationPresentationOptions options));
NS_ASSUME_NONNULL_END
