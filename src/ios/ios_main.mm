// ios_main.mm — iOS entry point (bazomba).
// Mirrors src/nx/nx_main.cpp: set up the game directory, build the
// command line with the 2 GB RAM preset, then hand control to the game's
// WinMain (src/win32/win_main.cpp), which never returns.
//
// Game data lives in Documents/BO1/ (main/ + zone/ + localization.txt),
// copied there by the player on first run. Log: Documents/kisakblack.log.
// Shader cache: Library/Caches (disk, not RAM) — precache OFF, on-demand
// pipelines only, live-pipeline cap 300.
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdio.h>
#include <string.h>
#include "ios_touch.h"

extern "C" int WinMain(void *hInstance, void *hPrevInstance, char *lpCmdLine, int nCmdShow);
extern "C" void IOS_SetButtons(unsigned short buttons);

// Game directory, for the engine's file layer.
static char s_gameDir[1024];
extern "C" const char *IOS_GetGameDir(void) { return s_gameDir; }

@interface BO1View : UIView
@end
@implementation BO1View
+ (Class)layerClass { return [CAMetalLayer class]; }
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.userInteractionEnabled = YES;
        CAMetalLayer *layer = (CAMetalLayer *)self.layer;
        layer.device = MTLCreateSystemDefaultDevice();
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES;
    }
    return self;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        IOS_TouchDown((int)(intptr_t)t, (float)p.x, (float)p.y,
                      (float)self.bounds.size.width, (float)self.bounds.size.height);
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        IOS_TouchMove((int)(intptr_t)t, (float)p.x, (float)p.y);
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        IOS_TouchUp((int)(intptr_t)t, (float)p.x, (float)p.y);
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}
@end

@interface BO1AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation BO1AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application; (void)launchOptions;
    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *gameDir = [[docs firstObject] stringByAppendingPathComponent:@"BO1"];
    [[NSFileManager defaultManager] createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];
    strncpy(s_gameDir, [gameDir UTF8String], sizeof(s_gameDir) - 1);

    // Log to Documents/kisakblack.log.
    NSString *logPath = [[docs firstObject] stringByAppendingPathComponent:@"kisakblack.log"];
    freopen([logPath UTF8String], "w", stdout);
    freopen([logPath UTF8String], "a", stderr);

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[UIViewController alloc] init];
    self.window.rootViewController.view = [[BO1View alloc] initWithFrame:self.window.bounds];
    [self.window makeKeyAndVisible];

    // 2 GB RAM preset. Shadows ON low is the user's explicit override.
    static char cmdline[2048];
    snprintf(cmdline, sizeof(cmdline),
        "allowdupe nodump "
        "+set r_mode 960x540 +set r_picmip 2 "
        "+set r_shadows 1 +set r_shadowMapSize 512 "
        "+set r_aa 0 +set r_aniso 2 +set r_postfx 0 "
        "+set r_shaderPrecache 0 +set bo1_vk_async 1 "
        "+set com_maxfps 30 +set r_vsync 1 "
        "+set name \"player\"");
    printf("bazomba iOS starting (dir: %s)\n", s_gameDir);
    printf("command line: %s\n", cmdline);

    // WinMain never returns (infinite Com_Frame loop), on a background
    // thread so UIKit keeps pumping touch / lifecycle events.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        WinMain((void *)1, NULL, cmdline, 1);
    });
    return YES;
}
@end

int main(int argc, char *argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([BO1AppDelegate class]));
    }
}
