// 内置浏览器的 Chromium 内核(CEF)桥接。给 Swift 看的纯 ObjC 接口,CEF 的 C++ 类型都留在 WAICEF.mm。
// 构建时没取 CEF(tools/fetch-cef.sh)就编成桩:WAICEFRuntime.isAvailable 为 NO,其余调用什么都不做。
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 应用对象。CEF 要求 NSApplication 实现 CefAppProtocol(在 .mm 的类扩展里声明);
/// main.swift 第一次取 NSApp 必须用 `WAICEFApplication.shared`。
@interface WAICEFApplication : NSApplication
@end

@interface WAICEFRuntimeConfig : NSObject
/// 浏览器资料目录(cookie、localStorage、缓存),跨启动保留。
@property(nonatomic, copy) NSString *rootCachePath;
/// Chromium 存 cookie 加密密钥的钥匙串条目;空则用 Chromium 默认名(会撞上本机别的 Chromium 应用)。
@property(nonatomic, copy, nullable) NSString *keychainService;
@property(nonatomic, copy, nullable) NSString *keychainAccount;
/// 界面语言,如 zh-CN。
@property(nonatomic, copy, nullable) NSString *locale;
@end

/// 整个进程一份的 Chromium:用到时才起(CefInitialize),退出前关掉所有浏览器再 CefShutdown。
@interface WAICEFRuntime : NSObject
/// 这个构建带了内核、包里也有框架。
@property(class, readonly) BOOL isAvailable;
@property(class, readonly) BOOL isRunning;
/// 把内核框架装进进程,只能在 main 最开头、还没有别的线程时调。框架一加载就替换整个进程的内存分配器,
/// 这时别的线程正在分配或释放内存就会崩。没装成的进程这次启动里不再能起内核。
+ (void)loadFramework;
/// 起内核。外部消息泵,不开远程调试端口(DevTools 只走进程内通道)。失败时 error 写中文原因。
+ (BOOL)startWithConfig:(WAICEFRuntimeConfig *)config error:(NSString *_Nullable *_Nullable)error;
/// 关掉所有浏览器(最多等 deadline 秒),再 CefShutdown,然后回调。没起过就直接回调。
+ (void)shutdownWithDeadline:(NSTimeInterval)deadline completion:(void (^)(void))completion;
@end

@class WAICEFBrowser;

/// 网页里右键点中的内容
@interface WAICEFContextMenu : NSObject
@property(nonatomic, copy, nullable) NSString *linkURL;
@property(nonatomic, copy) NSString *selectionText;
/// 点中的是已显示出来的图片时,它的地址
@property(nonatomic, copy, nullable) NSString *imageURL;
@property(nonatomic) BOOL isEditable;
@property(nonatomic) BOOL canCut;
@property(nonatomic) BOOL canCopy;
@property(nonatomic) BOOL canPaste;
@property(nonatomic) BOOL canSelectAll;
@end

/// 网页下载的一次进度快照,文件一律存进「下载」文件夹
@interface WAICEFDownload : NSObject
@property(nonatomic) uint32_t identifier;
@property(nonatomic, copy) NSString *path;
/// 下载的原始网址,没下完时可以照它重下
@property(nonatomic, copy) NSString *url;
@property(nonatomic) int64_t receivedBytes;
/// 服务器没给长度时 <= 0
@property(nonatomic) int64_t totalBytes;
@property(nonatomic) BOOL isComplete;
/// 取消或中断
@property(nonatomic) BOOL isCanceled;
@end

@protocol WAICEFBrowserDelegate <NSObject>
- (void)cefBrowserDidCreate:(WAICEFBrowser *)browser;
- (void)cefBrowser:(WAICEFBrowser *)browser addressChanged:(NSString *)url;
- (void)cefBrowser:(WAICEFBrowser *)browser titleChanged:(NSString *)title;
- (void)cefBrowser:(WAICEFBrowser *)browser
    loadingChanged:(BOOL)isLoading
         canGoBack:(BOOL)canGoBack
      canGoForward:(BOOL)canGoForward;
/// 主框架加载失败(用户中止不算)。
- (void)cefBrowser:(WAICEFBrowser *)browser loadFailed:(NSString *)url code:(int)code text:(NSString *)text;
/// 进程内 DevTools 通道回来的每一条原始消息(结果与事件),在主线程上。
- (void)cefBrowser:(WAICEFBrowser *)browser devToolsMessage:(NSData *)json;
- (void)cefBrowserDidClose:(WAICEFBrowser *)browser;
@optional
/// 网页的站点图标(PNG,按 2 倍像素出),页面声明的图标或默认的 /favicon.ico 下载完时回调。
- (void)cefBrowser:(WAICEFBrowser *)browser faviconChanged:(NSData *)png;
/// 网页里按了右键:系统菜单不弹,由 WAI 画自己的菜单。
- (void)cefBrowser:(WAICEFBrowser *)browser contextMenu:(WAICEFContextMenu *)menu;
/// 下载开始、有进度、完成或取消时回调,在主线程上。
- (void)cefBrowser:(WAICEFBrowser *)browser downloadUpdated:(WAICEFDownload *)download;
/// 网页打开新标签或弹窗:宿主返回挂载好 hostView 的空壳浏览器(不调 CreateBrowser),返回 nil 则取消弹窗。
- (nullable WAICEFBrowser *)cefBrowser:(WAICEFBrowser *)browser
                    createPopupWithURL:(NSString *)targetURL
                          inBackground:(BOOL)inBackground
    NS_SWIFT_NAME(cefBrowser(_:createPopupWithURL:inBackground:));
/// ⌘单击等要求在新标签打开的普通链接:当前页不跳转,由宿主开一个新网页标签。
- (void)cefBrowser:(WAICEFBrowser *)browser openURLInNewTab:(NSString *)url inBackground:(BOOL)inBackground
    NS_SWIFT_NAME(cefBrowser(_:openURLInNewTab:inBackground:));
@end

/// 网页的容器视图。焦点落在它里面,就是网页在接键盘。
@interface WAICEFHostView : NSView
@property(nonatomic, copy, nullable) void (^onUserInput)(void);
@end

/// 一个网页标签。浏览器挂在 hostView 里;hostView 由 Swift 在面板与停放窗口之间挪,
/// 不让它脱离窗口(脱离后 Chromium 不出帧:鼠标移动卡 5 秒、跨域框点不进去)。
@interface WAICEFBrowser : NSObject
@property(nonatomic, weak, nullable) id<WAICEFBrowserDelegate> delegate;
@property(nonatomic, readonly) WAICEFHostView *hostView;
@property(nonatomic, readonly) BOOL isCreated;
@property(nonatomic, readonly) BOOL isClosed;

/// 在 hostView 里建浏览器(异步,建好回调 cefBrowserDidCreate:)。内核没起时返回 nil。
- (nullable instancetype)initWithURL:(NSString *)url delegate:(id<WAICEFBrowserDelegate>)delegate;
/// 建弹窗专用的空壳浏览器(只备好 hostView 与客户端,由 CEF 的 OnBeforePopup 挂进子页面)。
- (nullable instancetype)initPopupWithDelegate:(nullable id<WAICEFBrowserDelegate>)delegate
    NS_SWIFT_NAME(init(popupDelegate:));
- (void)loadURL:(NSString *)url;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)stopLoad;
/// 把这个网址当下载处理(右键「下载链接」),进度经 downloadUpdated: 回来。
- (void)startDownload:(NSString *)url;
/// 经网页自己的会话(缓存、cookie)取一张图,按原始像素转成 PNG;取不到或解不开时给 nil。在主线程回调。
- (void)fetchImagePNG:(NSString *)url completion:(void (^)(NSData *_Nullable png))completion;
/// 取消一个还在进行的下载(按 WAICEFDownload.identifier);已结束的忽略
+ (void)cancelDownload:(uint32_t)identifier;
/// 对当前聚焦的框执行编辑命令
- (void)cutSelection;
- (void)copySelection;
- (void)pasteClipboard;
- (void)selectAllContent;
/// 把 hostView 挪回停放窗口(保持当前大小)。面板上不显示这个标签时调。
- (void)park;
/// 原样发一条 CDP 消息(JSON 文本),结果经 devToolsMessage: 回来。浏览器还没建好时返回 NO。
- (BOOL)sendDevTools:(NSString *)json;
/// 关掉浏览器;关完回调 cefBrowserDidClose:。
- (void)close;
@end

NS_ASSUME_NONNULL_END
