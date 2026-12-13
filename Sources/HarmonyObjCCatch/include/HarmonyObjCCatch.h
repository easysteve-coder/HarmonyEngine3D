#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Fängt NSExceptions aus AVAudioEngine-Aufrufen (connect/attach), die Swift
/// sonst nicht abfangen kann (R8-3a, Vorlage PlanariumObjCCatch). Über die
/// Grenze geht nur Name und Grund, keine Stack- oder Adressdaten.
@interface HarmonyObjCCatch : NSObject
+ (BOOL)perform:(NS_NOESCAPE void (^)(void))block error:(NSError *_Nullable *_Nullable)error;
@end
NS_ASSUME_NONNULL_END
