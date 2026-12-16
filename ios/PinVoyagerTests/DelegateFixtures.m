#import "DelegateFixtures.h"

// The frameworks own the initializers of all three callback arguments. Use
// Objective-C test doubles for just the public messages our delegates receive.
// Dispatch via the actual SDK protocols, without requesting device permissions.
@interface PVPhotoFixture : NSObject
@property(nonatomic, copy) NSData *bytes;
@end

@implementation PVPhotoFixture
- (NSData *)fileDataRepresentation { return self.bytes; }
@end

void DeliverPhoto(id<AVCapturePhotoCaptureDelegate> delegate, NSData *bytes) {
    PVPhotoFixture *photo = [PVPhotoFixture new];
    photo.bytes = bytes;
    [delegate captureOutput:[AVCapturePhotoOutput new] didFinishProcessingPhoto:(id)photo error:nil];
}

@interface PVAuthorizationFixture : NSObject
@property(nonatomic, strong) id<ASAuthorizationCredential> credential;
@end

@implementation PVAuthorizationFixture
@end

void DeliverPassword(id<ASAuthorizationControllerDelegate> delegate, ASAuthorizationController *controller) {
    PVAuthorizationFixture *authorization = [PVAuthorizationFixture new];
    authorization.credential = [ASPasswordCredential credentialWithUser:@"fixture" password:@"unused"];
    [delegate authorizationController:controller didCompleteWithAuthorization:(id)authorization];
}

@interface PVNotificationFixture : NSObject
@property(nonatomic, strong) UNNotificationRequest *request;
@property(nonatomic, strong) NSDate *date;
@end

@implementation PVNotificationFixture
@end

void PresentNotification(id<UNUserNotificationCenterDelegate> delegate,
                         void (^completion)(UNNotificationPresentationOptions options)) {
    PVNotificationFixture *notification = [PVNotificationFixture new];
    notification.request = [UNNotificationRequest requestWithIdentifier:@"sync"
                                                               content:[UNMutableNotificationContent new]
                                                               trigger:nil];
    notification.date = [NSDate date];
    [delegate userNotificationCenter:UNUserNotificationCenter.currentNotificationCenter
            willPresentNotification:(id)notification withCompletionHandler:completion];
}
