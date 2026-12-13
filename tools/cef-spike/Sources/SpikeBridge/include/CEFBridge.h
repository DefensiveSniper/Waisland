// 给 Swift 看的纯 ObjC 接口;CEF 的 C++ 类型都留在 .mm 里。
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/// CEF 要求宿主的 NSApplication 实现 CefAppProtocol(在 .mm 的类扩展里声明)。
/// 主程序第一次取 NSApp 时必须用 `CEFSpikeApplication.shared`。
@interface CEFSpikeApplication : NSApplication
@end

typedef void (^CEFHostEmit)(NSString *kind, NSString *payload);

@interface CEFHostOptions : NSObject
@property(nonatomic, copy) NSString *rootCachePath;
@property(nonatomic, copy, nullable) NSString *keychainService;
@property(nonatomic, copy, nullable) NSString *keychainAccount;
@property(nonatomic) BOOL mockKeychain;
@property(nonatomic) BOOL sandbox;
@end

@interface CEFHost : NSObject
/// 在主进程里 dlopen CEF 框架。要在 start 之前调。
+ (BOOL)loadFramework;
/// CefInitialize(外部消息泵,不开远程调试端口)。
+ (BOOL)startWithOptions:(CEFHostOptions *)options emit:(CEFHostEmit)emit;
/// 在 parent 里建一个浏览器(Alloy 风格,无 Chrome 外壳)。
+ (void)createBrowserInView:(NSView *)parent url:(NSString *)url;
/// 浏览器自己的 NSView;还没建好时为 nil。
+ (nullable NSView *)browserView;
/// 原样发一条 CDP 消息(JSON 文本),结果与事件经 emit("cdp", …) 回来。
+ (BOOL)sendDevTools:(NSString *)json;
+ (void)loadURL:(NSString *)url;
/// 告诉 Chromium 浏览器被藏起来/露出来(CefBrowserHost::WasHidden)。
+ (void)setBrowserHidden:(BOOL)hidden;
/// 关浏览器、等它关完再 CefShutdown,然后回调。
+ (void)shutdown:(void (^)(void))done;
@end

NS_ASSUME_NONNULL_END
