#import <Foundation/Foundation.h>

/// Exposed by NetworkDependencyGuard.swift (`@_cdecl`).
extern void ndg_install_network_guard(void);

/// Test-bundle bootstrap for the network-dependency guard (see
/// NetworkDependencyGuard.swift). Swift classes do not receive `+load`, and the
/// target's generated Info.plist has no principal class, so this Obj-C side
/// file is the supported hook: the Objective-C runtime invokes `+load` on every
/// class in the bundle image as it loads — before any test runs, before any
/// test-built session exists. It calls into the Swift installer exposed below
/// NetworkDependencyGuard.
@interface NetworkDependencyGuardBootstrap : NSObject
@end

@implementation NetworkDependencyGuardBootstrap
+ (void)load {
    ndg_install_network_guard();
}
@end
