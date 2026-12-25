// 内置浏览器的 Chromium 内核(CEF)桥接,接口说明见 include/WAICEF.h。
// 做法照 tools/cef-spike 的实测:外部消息泵(宿主自己跑 NSApp run)、Alloy 风格浏览器挂进宿主视图、
// 进程内 DevTools 通道(remote_debugging_port=0)、关浏览器时自己拆视图(不让 CEF 去关宿主窗口)。
#import "WAICEF.h"

#if __has_include("include/cef_app.h")
#define WAI_HAS_CEF 1
#else
#define WAI_HAS_CEF 0
#endif

static void RunLater(NSTimeInterval delay, void (^block)(void)) {
  NSTimer *timer = [NSTimer timerWithTimeInterval:delay repeats:NO block:^(NSTimer *_) { block(); }];
  [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}

@implementation WAICEFRuntimeConfig
@end

@implementation WAICEFContextMenu
@end

@implementation WAICEFHostView
@end

@implementation WAICEFDownload
@end

#if WAI_HAS_CEF

#include <map>
#include <set>
#include <string>

#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_image.h"
#include "include/wrapper/cef_library_loader.h"

// MARK: 应用对象

@interface WAICEFApplication () <CefAppProtocol> {
  BOOL handlingSendEvent_;
}
@end

@implementation WAICEFApplication
- (BOOL)isHandlingSendEvent { return handlingSendEvent_; }
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent { handlingSendEvent_ = handlingSendEvent; }
- (void)sendEvent:(NSEvent *)event {
  // 在 CEF 子视图收到输入前完成接管，其他标签与聊天保留原事件。
  NSView *target = nil;
  if (event.type == NSEventTypeKeyDown) {
    NSResponder *responder = event.window.firstResponder;
    if ([responder isKindOfClass:NSView.class]) target = (NSView *)responder;
  } else if (event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeRightMouseDown ||
             event.type == NSEventTypeOtherMouseDown) {
    NSView *content = event.window.contentView;
    target = [content hitTest:[content.superview convertPoint:event.locationInWindow fromView:nil]];
  }
  for (NSView *view = target; view; view = view.superview) {
    if (![view isKindOfClass:WAICEFHostView.class]) continue;
    BOOL (^input)(void) = ((WAICEFHostView *)view).onUserInput;
    if (input && input()) return;
    break;
  }
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}
@end

// MARK: 外部消息泵（对齐 CEF MainMessageLoopExternalPumpMac：单一定时器 + 33ms 兜底）

static constexpr int64_t kPumpTimerDelayPlaceholder = INT32_MAX;
static constexpr int64_t kPumpMaxTimerDelayMs = 1000 / 30;  // 33ms

static BOOL gRunning = NO;
static BOOL gShuttingDown = NO;
static BOOL gPumpActive = NO;
static BOOL gPumpReentrancyDetected = NO;
static NSTimer *gPumpTimer = nil;
static NSMutableArray<void (^)(void)> *gShutdownCompletions = nil;

static void ScheduleWork(int64_t delayMs);
static void OnScheduleWork(int64_t delayMs);
static void OnPumpTimerTimeout(void);

@interface WAICEFPumpHandler : NSObject
- (void)scheduleWork:(NSNumber *)delayMs;
@end

@implementation WAICEFPumpHandler
- (void)scheduleWork:(NSNumber *)delayMs {
  OnScheduleWork(delayMs.longLongValue);
}
@end

static WAICEFPumpHandler *gPumpHandler = nil;

static void KillPumpTimer(void) {
  if (gPumpTimer) {
    [gPumpTimer invalidate];
    gPumpTimer = nil;
  }
}

static void SetPumpTimer(int64_t delayMs) {
  NSTimeInterval interval = (NSTimeInterval)delayMs / 1000.0;
  gPumpTimer = [NSTimer timerWithTimeInterval:interval repeats:NO block:^(NSTimer *_) {
    OnPumpTimerTimeout();
  }];
  // CommonModes 覆盖默认与事件跟踪模式，拖拽或开菜单期间也能继续泵送
  [NSRunLoop.mainRunLoop addTimer:gPumpTimer forMode:NSRunLoopCommonModes];
}

static BOOL PerformPumpWork(void) {
  if (gPumpActive) {
    // 重入时记下标记，待外层 CefDoMessageLoopWork 返回后立刻补泵
    gPumpReentrancyDetected = YES;
    return NO;
  }
  gPumpReentrancyDetected = NO;
  gPumpActive = YES;
  CefDoMessageLoopWork();
  gPumpActive = NO;
  return gPumpReentrancyDetected;
}

static void DoWork(void) {
  if (!gRunning) return;
  BOOL wasReentrant = PerformPumpWork();
  if (!gRunning) return;
  if (wasReentrant) {
    ScheduleWork(0);
  } else if (!gPumpTimer) {
    // CEF 外部泵 10ms 截断不会自回调，必须无条件补挂 33ms 兜底定时器
    ScheduleWork(kPumpTimerDelayPlaceholder);
  }
}

static void OnScheduleWork(int64_t delayMs) {
  if (!gRunning) return;
  if (delayMs == kPumpTimerDelayPlaceholder && gPumpTimer) {
    return;
  }
  KillPumpTimer();
  if (delayMs <= 0) {
    DoWork();
  } else {
    if (delayMs > kPumpMaxTimerDelayMs) delayMs = kPumpMaxTimerDelayMs;
    SetPumpTimer(delayMs);
  }
}

static void OnPumpTimerTimeout(void) {
  KillPumpTimer();
  DoWork();
}

static void ScheduleWork(int64_t delayMs) {
  WAICEFPumpHandler *handler = gPumpHandler;
  if (!handler) return;
  [handler performSelector:@selector(scheduleWork:)
                  onThread:NSThread.mainThread
                withObject:@(delayMs)
             waitUntilDone:NO
                     modes:@[NSRunLoopCommonModes]];
}

// MARK: CefApp

class WAIApp : public CefApp, public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }

  void OnBeforeCommandLineProcessing(const CefString &processType, CefRefPtr<CefCommandLine> commandLine) override {
    if (!processType.empty()) return;
    // 少一些后台联网:组件更新(规则包、字典等)与后台服务。网页自己的请求不受影响。
    commandLine->AppendSwitch("disable-component-update");
    commandLine->AppendSwitch("disable-background-networking");
    commandLine->AppendSwitch("disable-domain-reliability");
    commandLine->AppendSwitch("disable-sync");
    commandLine->AppendSwitch("no-pings");
    // 上面两个开关管不住的后台服务(网络日志里实测到):自动填充服务器(会把网页表单的签名发给 Google)、
    // 网络授时、优化指南、AI 模式资格查询。并进 CEF 自己的 disable-features 列表,不覆盖它。
    std::string disabled = commandLine->GetSwitchValue("disable-features").ToString();
    for (const char *feature : {"AutofillServerCommunication", "NetworkTimeServiceQuerying",
                                "OptimizationHints", "OptimizationHintsFetching", "OptimizationGuideModelDownloading",
                                "AimEnabled", "AimServerRequestOnStartupEnabled"}) {
      disabled += (disabled.empty() ? "" : ",") + std::string(feature);
    }
    commandLine->AppendSwitchWithValue("disable-features", disabled);
    // 窗口被完全盖住时 Chromium 默认把页面当隐藏、不出帧:鼠标移动卡 5 秒,跨域框里的点击报成功却没点中。
    commandLine->AppendSwitch("disable-backgrounding-occluded-windows");
    // 排查用:WAI_CEF_NETLOG=<文件> 时把 Chromium 的网络日志写到那里,看它自己连了哪些网站
    if (const char *netlog = getenv("WAI_CEF_NETLOG")) commandLine->AppendSwitchWithValue("log-net-log", netlog);
    // 离屏出图带临时资料目录起内核,cookie 密钥用 Chromium 的内存假钥匙串,不碰用户钥匙串
    if (getenv("WAI_SNAPSHOT_BROWSER") && getenv("WAI_BROWSER_ROOT")) commandLine->AppendSwitch("use-mock-keychain");
  }

  void OnScheduleMessagePumpWork(int64_t delayMs) override { ScheduleWork(delayMs); }

 private:
  IMPLEMENT_REFCOUNTING(WAIApp);
};

// MARK: 浏览器登记(退出时逐个关)

@interface WAICEFBrowser ()
- (void)didCreate:(CefRefPtr<CefBrowser>)browser;
- (void)didClose;
- (void)forwardDevTools:(const void *)message size:(size_t)size;
- (void)forwardAddress:(NSString *)url;
- (void)forwardTitle:(NSString *)title;
- (void)expectFavicon:(NSString *)url;
- (void)forwardFavicon:(NSData *)png url:(NSString *)url;
- (void)forwardLoading:(BOOL)loading back:(BOOL)back forward:(BOOL)forward;
- (void)forwardError:(NSString *)url code:(int)code text:(NSString *)text;
- (void)forwardContextMenu:(WAICEFContextMenu *)menu;
- (CefRefPtr<CefClient>)clientRef;
- (nullable WAICEFBrowser *)createPopupWithURL:(NSString *)url inBackground:(BOOL)inBackground;
- (void)setPendingCleanup:(nullable void (^)(void))cleanup;
- (void)didAbortPopup;
- (void)openURLInNewTab:(NSString *)url inBackground:(BOOL)inBackground;
- (void)forwardDownload:(WAICEFDownload *)download;
@end

static NSHashTable<WAICEFBrowser *> *gLiveBrowsers;
static CefScopedLibraryLoader *gLoader;
static NSWindow *gParkingWindow;

static NSString *NS(const CefString &s) { return [NSString stringWithUTF8String:s.ToString().c_str()] ?: @""; }

static bool IsAllowedURL(const CefString &cefUrl) {
  std::string url = cefUrl.ToString();
  size_t colon = url.find(':');
  if (colon == std::string::npos) return false;
  std::string scheme = url.substr(0, colon);
  for (auto &c : scheme) c = (char)tolower(c);
  static const std::set<std::string> allowed = {"http", "https", "file", "about", "data", "blob"};
  return allowed.count(scheme) != 0;
}

// 进行中下载的取消句柄,只在 CEF UI 线程(主线程)读写;下载结束即移除
static std::map<uint32_t, CefRefPtr<CefDownloadItemCallback>> &ActiveDownloads() {
  static std::map<uint32_t, CefRefPtr<CefDownloadItemCallback>> active;
  return active;
}

static bool IsPdfViewerURL(const CefString &url) {
  return url.ToString().rfind("chrome-extension://mhjfbmdgcfjbbpaeojofohoefgiehjai/", 0) == 0;
}

static NSString *UniqueDownloadPath(NSString *name) {
  NSURL *dir = [NSFileManager.defaultManager URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask].firstObject;
  NSString *folder = dir.path ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
  NSString *base = name.stringByDeletingPathExtension, *ext = name.pathExtension;
  NSString *path = [folder stringByAppendingPathComponent:name];
  for (int i = 1; [NSFileManager.defaultManager fileExistsAtPath:path]; i++) {
    NSString *candidate = [NSString stringWithFormat:@"%@ (%d)", base, i];
    if (ext.length) candidate = [candidate stringByAppendingPathExtension:ext];
    path = [folder stringByAppendingPathComponent:candidate];
  }
  return path;
}

/// 停放窗口:从不显示。没在面板上的标签(切走的、面板收起时的)把 hostView 挂在这里,保持在窗口里。
static NSWindow *ParkingWindow() {
  if (!gParkingWindow) {
    gParkingWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 900, 700)
                                                 styleMask:NSWindowStyleMaskBorderless
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
    gParkingWindow.releasedWhenClosed = NO;
  }
  return gParkingWindow;
}

// MARK: CefClient

/// 站点图标下载完:取 2 倍像素的 PNG 交给 WAICEFBrowser,它只认最近一次要的那个网址。
class WAIFaviconCallback : public CefDownloadImageCallback {
 public:
  explicit WAIFaviconCallback(WAICEFBrowser *owner) : owner_(owner) {}

  void OnDownloadImageFinished(const CefString &image_url, int http_status_code,
                               CefRefPtr<CefImage> image) override {
    if (!image || image->IsEmpty()) return;
    int width = 0, height = 0;
    CefRefPtr<CefBinaryValue> png = image->GetAsPNG(2.0f, true, width, height);
    if (!png) return;
    NSMutableData *data = [NSMutableData dataWithLength:png->GetSize()];
    png->GetData(data.mutableBytes, data.length, 0);
    [owner_ forwardFavicon:data url:NS(image_url)];
  }

 private:
  __weak WAICEFBrowser *owner_;
  IMPLEMENT_REFCOUNTING(WAIFaviconCallback);
};

/// 「复制图像」的图下载完:取像素最多的一份转 PNG。
class WAIImageCallback : public CefDownloadImageCallback {
 public:
  explicit WAIImageCallback(void (^completion)(NSData *)) : completion_([completion copy]) {}

  void OnDownloadImageFinished(const CefString &image_url, int http_status_code,
                               CefRefPtr<CefImage> image) override {
    NSMutableData *data = nil;
    int width = 0, height = 0;
    CefRefPtr<CefBinaryValue> png;
    if (image && !image->IsEmpty()) png = image->GetAsPNG(NSScreen.mainScreen.backingScaleFactor, true, width, height);
    if (png) {
      data = [NSMutableData dataWithLength:png->GetSize()];
      png->GetData(data.mutableBytes, data.length, 0);
    }
    completion_(data);
  }

 private:
  void (^completion_)(NSData *);
  IMPLEMENT_REFCOUNTING(WAIImageCallback);
};

class WAIClient : public CefClient,
                  public CefLifeSpanHandler,
                  public CefDisplayHandler,
                  public CefLoadHandler,
                  public CefRequestHandler,
                  public CefContextMenuHandler,
                  public CefDownloadHandler,
                  public CefDevToolsMessageObserver {
 public:
  explicit WAIClient(WAICEFBrowser *owner) : owner_(owner) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }

  // 不弹 Chromium 的系统菜单:把点中的内容交给 WAI 画自绘菜单
  bool RunContextMenu(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefContextMenuParams> params, CefRefPtr<CefMenuModel> model,
                      CefRefPtr<CefRunContextMenuCallback> callback) override {
    WAICEFContextMenu *menu = [[WAICEFContextMenu alloc] init];
    NSString *link = NS(params->GetLinkUrl());
    if (!link.length) link = NS(params->GetUnfilteredLinkUrl());
    menu.linkURL = link.length ? link : nil;
    menu.selectionText = NS(params->GetSelectionText());
    if (params->GetMediaType() == CM_MEDIATYPE_IMAGE && params->HasImageContents()) {
      NSString *image = NS(params->GetSourceUrl());
      menu.imageURL = image.length ? image : nil;
    }
    menu.isEditable = params->IsEditable();
    int flags = params->GetEditStateFlags();
    menu.canCut = (flags & CM_EDITFLAG_CAN_CUT) != 0;
    menu.canCopy = (flags & CM_EDITFLAG_CAN_COPY) != 0;
    menu.canPaste = (flags & CM_EDITFLAG_CAN_PASTE) != 0;
    menu.canSelectAll = (flags & CM_EDITFLAG_CAN_SELECT_ALL) != 0;
    callback->Cancel();
    [owner_ forwardContextMenu:menu];
    return true;
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    registration_ = browser->GetHost()->AddDevToolsMessageObserver(this);
    [owner_ didCreate:browser];
  }

  // 默认 false 会给浏览器所在的顶层窗口发 performClose:,把 WAI 主窗口关掉。
  // 改用 CommonModes 定时器摘视图:主队列块触发退出时 dispatch_async(main) 不会派发。
  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    NSView *view = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
    RunLater(0, ^{ [view removeFromSuperview]; });
    return true;
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    if (!pendingPopups_.empty()) {
      auto pending = std::move(pendingPopups_);
      pendingPopups_.clear();
      for (auto &entry : pending) {
        WAICEFBrowser *popup = entry.second;
        if (!popup || popup.isCreated || popup.isClosed) continue;
        [popup close];
        // 兜底:父页先销毁时 CEF 可能不再补发 OnBeforePopupAborted
        RunLater(1.0, ^{
          if (!popup.isCreated && !popup.isClosed) [popup didAbortPopup];
        });
      }
    }
    registration_ = nullptr;
    [owner_ didClose];
  }

  // Alloy 默认取消一切下载:这里直接存进「下载」文件夹(重名加序号),进度交给宿主显示。
  bool OnBeforeDownload(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDownloadItem> download_item,
                        const CefString &suggested_name, CefRefPtr<CefBeforeDownloadCallback> callback) override {
    NSString *name = NS(suggested_name).lastPathComponent;
    if (!name.length || [name isEqualToString:@"/"]) name = @"download";
    callback->Continue(UniqueDownloadPath(name).UTF8String, false);
    return true;
  }

  void OnDownloadUpdated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDownloadItem> item,
                         CefRefPtr<CefDownloadItemCallback> callback) override {
    NSString *path = NS(item->GetFullPath());
    if (!path.length) return;  // OnBeforeDownload 之前的更新还没有落盘位置
    WAICEFDownload *download = [[WAICEFDownload alloc] init];
    download.identifier = item->GetId();
    download.path = path;
    download.url = NS(item->GetURL());
    download.receivedBytes = item->GetReceivedBytes();
    download.totalBytes = item->GetTotalBytes();
    download.isComplete = item->IsComplete();
    download.isCanceled = item->IsCanceled() || item->IsInterrupted();
    if (download.isComplete || download.isCanceled) {
      ActiveDownloads().erase(download.identifier);
    } else {
      ActiveDownloads()[download.identifier] = callback;
    }
    [owner_ forwardDownload:download];
  }

  // 把弹窗与新标签收编进宿主面板,保留 window.opener 与 POST 上下文;无手势与非法协议仍拦截。
  bool OnBeforePopup(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int popup_id,
                     const CefString &target_url, const CefString &target_frame_name,
                     WindowOpenDisposition target_disposition, bool user_gesture,
                     const CefPopupFeatures &popupFeatures, CefWindowInfo &windowInfo,
                     CefRefPtr<CefClient> &client, CefBrowserSettings &settings,
                     CefRefPtr<CefDictionaryValue> &extra_info, bool *no_javascript_access) override {
    if (!gRunning || gShuttingDown) return true;
    if (target_disposition == CEF_WOD_CURRENT_TAB) {
      if (!target_url.empty() && IsAllowedURL(target_url)) browser->GetMainFrame()->LoadURL(target_url);
      return true;
    }
    if (!user_gesture) return true;
    if (target_disposition == CEF_WOD_SAVE_TO_DISK || target_disposition == CEF_WOD_OFF_THE_RECORD ||
        target_disposition == CEF_WOD_IGNORE_ACTION) {
      return true;
    }
    if (!target_url.empty() && !IsAllowedURL(target_url)) return true;

    BOOL inBackground = (target_disposition == CEF_WOD_NEW_BACKGROUND_TAB);
    WAICEFBrowser *popup = [owner_ createPopupWithURL:NS(target_url) inBackground:inBackground];
    if (!popup || popup == owner_ || popup.isClosed || ![popup clientRef]) return true;

    pendingPopups_[popup_id] = popup;
    CefRefPtr<WAIClient> openerClient(this);
    [popup setPendingCleanup:^{ openerClient->ClearPendingPopup(popup_id); }];

    NSRect b = popup.hostView.bounds;
    windowInfo.SetAsChild((__bridge void *)popup.hostView, CefRect(0, 0, (int)b.size.width, (int)b.size.height));
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    client = [popup clientRef];
    return false;
  }

  void OnBeforePopupAborted(CefRefPtr<CefBrowser> browser, int popup_id) override {
    auto it = pendingPopups_.find(popup_id);
    if (it == pendingPopups_.end()) return;
    WAICEFBrowser *popup = it->second;
    pendingPopups_.erase(it);
    [popup didAbortPopup];
  }

  // ⌘单击(后台)、⌘⇧单击(前台)、中键点普通链接:开新标签,不在当前页跳转。
  bool OnOpenURLFromTab(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString &target_url,
                        WindowOpenDisposition target_disposition, bool user_gesture) override {
    if (!gRunning || gShuttingDown) return false;
    if (!user_gesture || target_url.empty() || !IsAllowedURL(target_url)) return false;
    switch (target_disposition) {
      case CEF_WOD_NEW_FOREGROUND_TAB:
      case CEF_WOD_NEW_BACKGROUND_TAB:
      case CEF_WOD_NEW_WINDOW:
      case CEF_WOD_NEW_POPUP:
        [owner_ openURLInNewTab:NS(target_url) inBackground:(target_disposition == CEF_WOD_NEW_BACKGROUND_TAB)];
        return true;
      default:
        return false;
    }
  }

  // 只放行网页与本地文件相关的协议;chrome://、外部应用协议(mailto: 等)一律不开。
  // 内置 PDF 阅读器跑在它自己的扩展地址下,拦掉它 PDF 就打不开,单独放行。
  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request,
                      bool user_gesture, bool is_redirect) override {
    if (IsPdfViewerURL(request->GetURL())) return false;
    return !IsAllowedURL(request->GetURL());
  }

  void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, const CefString &url) override {
    if (frame->IsMain()) [owner_ forwardAddress:NS(url)];
  }

  void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) override {
    [owner_ forwardTitle:NS(title)];
  }

  // 第一个候选就是页面声明的图标;没声明时 Chromium 给的是站点根上的 /favicon.ico。最大取 32,Retina 上 16pt 显示才清楚。
  void OnFaviconURLChange(CefRefPtr<CefBrowser> browser, const std::vector<CefString> &icon_urls) override {
    if (icon_urls.empty()) return;
    [owner_ expectFavicon:NS(icon_urls[0])];
    browser->GetHost()->DownloadImage(icon_urls[0], true, 32, false, new WAIFaviconCallback(owner_));
  }

  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool isLoading, bool canGoBack,
                            bool canGoForward) override {
    [owner_ forwardLoading:isLoading back:canGoBack forward:canGoForward];
  }

  void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, ErrorCode errorCode,
                   const CefString &errorText, const CefString &failedUrl) override {
    if (!frame->IsMain() || errorCode == ERR_ABORTED) return;  // 用户停止或点了新链接
    [owner_ forwardError:NS(failedUrl) code:(int)errorCode text:NS(errorText)];
  }

  bool OnDevToolsMessage(CefRefPtr<CefBrowser> browser, const void *message, size_t message_size) override {
    [owner_ forwardDevTools:message size:message_size];
    return true;  // 已处理,不再拆成 OnDevToolsMethodResult / OnDevToolsEvent
  }

  void ClearPendingPopup(int popup_id) { pendingPopups_.erase(popup_id); }

 private:
  __weak WAICEFBrowser *owner_;
  CefRefPtr<CefRegistration> registration_;
  std::map<int, __weak WAICEFBrowser *> pendingPopups_;
  IMPLEMENT_REFCOUNTING(WAIClient);
};

// MARK: WAICEFRuntime

@implementation WAICEFRuntime

+ (NSString *)frameworkPath {
  return [NSBundle.mainBundle.privateFrameworksPath
      stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
}

+ (BOOL)isAvailable {
  NSString *helper = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"WAI Helper.app"];
  return [NSFileManager.defaultManager fileExistsAtPath:[self frameworkPath]] &&
         [NSFileManager.defaultManager fileExistsAtPath:helper];
}

+ (BOOL)isRunning { return gRunning; }

+ (void)loadFramework {
  if (gLoader || !self.isAvailable) return;
  CefScopedLibraryLoader *loader = new CefScopedLibraryLoader();
  if (loader->LoadInMain()) {
    gLoader = loader;
  } else {
    delete loader;
  }
}

+ (BOOL)startWithConfig:(WAICEFRuntimeConfig *)config error:(NSString **)error {
  if (gShuttingDown) {
    if (error) *error = @"浏览器内核正在退出";
    return NO;
  }
  if (gRunning) return YES;
  if (!self.isAvailable) {
    if (error) *error = @"这个安装包里没有浏览器内核";
    return NO;
  }
  // 不在这里补加载:此刻进程里已经有别的线程,现装框架会崩(见 loadFramework)
  if (!gLoader) {
    if (error) *error = @"浏览器内核加载失败，重启 WAI 再试";
    return NO;
  }
  // CefMainArgs 只用来带开关;主进程不跑 CefExecuteProcess(子进程是单独的 helper)
  static char *argv[] = {(char *)"WAI", nullptr};
  CefMainArgs mainArgs(1, argv);

  CefSettings settings;
  settings.no_sandbox = false;
  settings.external_message_pump = true;
  settings.remote_debugging_port = 0;  // 不开端口:登录态落盘后,开端口等于把它交给本机任何进程
  settings.persist_session_cookies = true;
  settings.log_severity = LOGSEVERITY_WARNING;
  settings.command_line_args_disabled = true;  // WAI 自己的启动参数不交给 Chromium 解析
  NSString *root = config.rootCachePath;
  CefString(&settings.root_cache_path) = root.UTF8String;
  CefString(&settings.cache_path) = [root stringByAppendingPathComponent:@"Default"].UTF8String;
  CefString(&settings.log_file) = [root stringByAppendingPathComponent:@"chromium.log"].UTF8String;
  if (config.locale.length) CefString(&settings.locale) = config.locale.UTF8String;
  if (config.keychainService.length) CefString(&settings.keychain_service_name) = config.keychainService.UTF8String;
  if (config.keychainAccount.length) CefString(&settings.keychain_account_name) = config.keychainAccount.UTF8String;
  NSString *helper = [NSBundle.mainBundle.privateFrameworksPath
      stringByAppendingPathComponent:@"WAI Helper.app/Contents/MacOS/WAI Helper"];
  CefString(&settings.browser_subprocess_path) = helper.UTF8String;

  if (!gPumpHandler) gPumpHandler = [[WAICEFPumpHandler alloc] init];
  CefRefPtr<WAIApp> app = new WAIApp();
  if (!CefInitialize(mainArgs, settings, app.get(), nullptr)) {
    if (error) *error = @"浏览器内核启动失败";
    return NO;
  }
  gRunning = YES;
  gLiveBrowsers = [NSHashTable weakObjectsHashTable];
  ScheduleWork(0);
  return YES;
}

/// 关完(或等到点)之后总在下一拍才回调:调用方是 applicationShouldTerminate,
/// 先返回 terminateLater,再收到「可以退出」的回复。
/// 「下一拍」用定时器,不用主队列:退出可能就是主队列上的一个块触发的(自绘菜单的动作),
/// 那个块没返回之前主队列不再派发,系统又在里面转着等回复,会一直等下去。
+ (void)shutdownWithDeadline:(NSTimeInterval)deadline completion:(void (^)(void))completion {
  if (!gRunning) {
    RunLater(0, completion);
    return;
  }
  if (gShuttingDown) {
    [gShutdownCompletions addObject:[completion copy]];
    return;
  }
  // 一旦进入退出即锁定新建浏览器，防止关闭回调期间又拉起新实例干扰 CefShutdown。
  gShuttingDown = YES;
  gShutdownCompletions = [NSMutableArray arrayWithObject:[completion copy]];
  NSArray<WAICEFBrowser *> *live = [gLiveBrowsers.allObjects filteredArrayUsingPredicate:
      [NSPredicate predicateWithBlock:^BOOL(WAICEFBrowser *b, id _) { return !b.isClosed; }]];
  for (WAICEFBrowser *b in live) [b close];
  NSDate *until = [NSDate dateWithTimeIntervalSinceNow:deadline];
  RunLater(0, ^{ [self finishShutdown:live until:until]; });
}

+ (void)finishShutdown:(NSArray<WAICEFBrowser *> *)live until:(NSDate *)until {
  BOOL allClosed = YES;
  for (WAICEFBrowser *b in live) allClosed = allClosed && b.isClosed;
  if (!allClosed && [until timeIntervalSinceNow] > 0) {
    RunLater(0.05, ^{ [self finishShutdown:live until:until]; });
    return;
  }
  BOOL wasRunning = gRunning;
  gRunning = NO;
  KillPumpTimer();
  gPumpActive = NO;
  gPumpReentrancyDetected = NO;
  if (wasRunning && allClosed) {
    CefShutdown();  // 浏览器没关完时不调:带着活浏览器 CefShutdown 会崩,直接退出由 Chromium 下次启动收拾
  }
  NSArray<void (^)(void)> *completions = gShutdownCompletions;
  gShutdownCompletions = nil;
  for (void (^cb)(void) in completions) cb();
}

@end

// MARK: WAICEFBrowser

@implementation WAICEFBrowser {
  CefRefPtr<CefBrowser> browser_;
  CefRefPtr<WAIClient> client_;
  NSString *pendingURL_;
  BOOL closeRequested_;
  WAICEFBrowser *closingSelf_;  // 关闭途中自己留住自己,等 OnBeforeClose,退出时才数得清
  NSString *faviconURL_;        // 最近一次要下载的图标;晚到的旧页面图标不认
  void (^pendingCleanup_)(void);
}

- (nullable instancetype)initPopupWithDelegate:(nullable id<WAICEFBrowserDelegate>)delegate {
  if (!gRunning || gShuttingDown) return nil;
  if (!(self = [super init])) return nil;
  _delegate = delegate;
  NSWindow *parking = ParkingWindow();
  _hostView = [[WAICEFHostView alloc] initWithFrame:parking.contentView.bounds];
  _hostView.autoresizesSubviews = YES;
  [parking.contentView addSubview:_hostView];
  [gLiveBrowsers addObject:self];
  client_ = new WAIClient(self);
  return self;
}

- (instancetype)initWithURL:(NSString *)url delegate:(id<WAICEFBrowserDelegate>)delegate {
  if (!(self = [self initPopupWithDelegate:delegate])) return nil;
  CefWindowInfo info;
  NSRect b = _hostView.bounds;
  info.SetAsChild((__bridge void *)_hostView, CefRect(0, 0, (int)b.size.width, (int)b.size.height));
  info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  CefBrowserSettings browserSettings;
  CefBrowserHost::CreateBrowser(info, client_, url.UTF8String, browserSettings, nullptr, nullptr);
  return self;
}

- (BOOL)isCreated { return browser_ != nullptr; }

- (CefRefPtr<CefClient>)clientRef { return client_; }

- (void)setPendingCleanup:(nullable void (^)(void))cleanup { pendingCleanup_ = [cleanup copy]; }

- (nullable WAICEFBrowser *)createPopupWithURL:(NSString *)url inBackground:(BOOL)inBackground {
  if (![_delegate respondsToSelector:@selector(cefBrowser:createPopupWithURL:inBackground:)]) return nil;
  NSRect frame = _hostView.bounds;
  if (frame.size.width > 50 && frame.size.height > 50) {
    [ParkingWindow() setContentSize:frame.size];
  }
  return [_delegate cefBrowser:self createPopupWithURL:url inBackground:inBackground];
}

- (void)openURLInNewTab:(NSString *)url inBackground:(BOOL)inBackground {
  if ([_delegate respondsToSelector:@selector(cefBrowser:openURLInNewTab:inBackground:)]) {
    [_delegate cefBrowser:self openURLInNewTab:url inBackground:inBackground];
  }
}

- (void)didAbortPopup {
  pendingCleanup_ = nil;
  if (!_isClosed) [self didClose];
}

- (void)didCreate:(CefRefPtr<CefBrowser>)browser {
  if (pendingCleanup_) {
    void (^cleanup)(void) = pendingCleanup_;
    pendingCleanup_ = nil;
    cleanup();
  }
  browser_ = browser;
  NSView *view = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
  view.frame = _hostView.bounds;
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  if (closeRequested_) {
    browser_->GetHost()->CloseBrowser(true);
    return;
  }
  if (pendingURL_) {
    browser_->GetMainFrame()->LoadURL(pendingURL_.UTF8String);
    pendingURL_ = nil;
  }
  [_delegate cefBrowserDidCreate:self];
}

- (void)didClose {
  browser_ = nullptr;
  client_ = nullptr;
  _isClosed = YES;
  [_hostView removeFromSuperview];
  [gLiveBrowsers removeObject:self];
  [_delegate cefBrowserDidClose:self];
  closingSelf_ = nil;
}

- (void)forwardDevTools:(const void *)message size:(size_t)size {
  [_delegate cefBrowser:self devToolsMessage:[NSData dataWithBytes:message length:size]];
}
- (void)forwardAddress:(NSString *)url { [_delegate cefBrowser:self addressChanged:url]; }
- (void)forwardTitle:(NSString *)title { [_delegate cefBrowser:self titleChanged:title]; }
- (void)expectFavicon:(NSString *)url { faviconURL_ = url; }
- (void)forwardFavicon:(NSData *)png url:(NSString *)url {
  if (![url isEqualToString:faviconURL_]) return;
  if ([_delegate respondsToSelector:@selector(cefBrowser:faviconChanged:)]) {
    [_delegate cefBrowser:self faviconChanged:png];
  }
}
- (void)forwardLoading:(BOOL)loading back:(BOOL)back forward:(BOOL)forward {
  [_delegate cefBrowser:self loadingChanged:loading canGoBack:back canGoForward:forward];
}
- (void)forwardError:(NSString *)url code:(int)code text:(NSString *)text {
  [_delegate cefBrowser:self loadFailed:url code:code text:text];
}

- (void)forwardContextMenu:(WAICEFContextMenu *)menu {
  if ([_delegate respondsToSelector:@selector(cefBrowser:contextMenu:)]) {
    [_delegate cefBrowser:self contextMenu:menu];
  }
}

- (void)forwardDownload:(WAICEFDownload *)download {
  if ([_delegate respondsToSelector:@selector(cefBrowser:downloadUpdated:)]) {
    [_delegate cefBrowser:self downloadUpdated:download];
  }
}

- (void)startDownload:(NSString *)url {
  if (browser_ && url.length) browser_->GetHost()->StartDownload(url.UTF8String);
}

- (void)fetchImagePNG:(NSString *)url completion:(void (^)(NSData *_Nullable))completion {
  if (!browser_ || !url.length) return completion(nil);
  browser_->GetHost()->DownloadImage(url.UTF8String, false, 0, false, new WAIImageCallback(completion));
}

+ (void)cancelDownload:(uint32_t)identifier {
  auto found = ActiveDownloads().find(identifier);
  if (found == ActiveDownloads().end()) return;
  found->second->Cancel();
  ActiveDownloads().erase(found);
}

- (CefRefPtr<CefFrame>)focusedFrame {
  return browser_ ? browser_->GetFocusedFrame() : nullptr;
}
- (void)cutSelection { if (auto frame = [self focusedFrame]) frame->Cut(); }
- (void)copySelection { if (auto frame = [self focusedFrame]) frame->Copy(); }
- (void)pasteClipboard { if (auto frame = [self focusedFrame]) frame->Paste(); }
- (void)selectAllContent { if (auto frame = [self focusedFrame]) frame->SelectAll(); }

- (void)loadURL:(NSString *)url {
  if (browser_) browser_->GetMainFrame()->LoadURL(url.UTF8String);
  else pendingURL_ = [url copy];
}
- (void)goBack { if (browser_) browser_->GoBack(); }
- (void)goForward { if (browser_) browser_->GoForward(); }
- (void)reload { if (browser_) browser_->Reload(); }
- (void)stopLoad { if (browser_) browser_->StopLoad(); }

- (void)park {
  NSWindow *parking = ParkingWindow();
  if (_isClosed || _hostView.window == parking) return;
  NSRect frame = _hostView.frame;
  [_hostView removeFromSuperview];
  // 页面在停放时也按面板上的大小排版,WAI 看到的快照与坐标和显示时一致
  if (frame.size.width > 50 && frame.size.height > 50) {
    [parking setContentSize:frame.size];
    _hostView.frame = NSMakeRect(0, 0, frame.size.width, frame.size.height);
  } else {
    _hostView.frame = parking.contentView.bounds;
  }
  [parking.contentView addSubview:_hostView];
}

- (BOOL)sendDevTools:(NSString *)json {
  if (!browser_) return NO;
  const char *bytes = json.UTF8String;
  return browser_->GetHost()->SendDevToolsMessage(bytes, strlen(bytes));
}

- (void)close {
  if (_isClosed || closeRequested_) return;
  closeRequested_ = YES;
  closingSelf_ = self;
  if (browser_) browser_->GetHost()->CloseBrowser(true);
  // 还没建好时等 didCreate 里关
}

@end

#else  // 没带 CEF 的桩

@implementation WAICEFApplication
@end

@implementation WAICEFRuntime
+ (BOOL)isAvailable { return NO; }
+ (BOOL)isRunning { return NO; }
+ (void)loadFramework {}
+ (BOOL)startWithConfig:(WAICEFRuntimeConfig *)config error:(NSString **)error {
  if (error) *error = @"这个构建没有带浏览器内核";
  return NO;
}
+ (void)shutdownWithDeadline:(NSTimeInterval)deadline completion:(void (^)(void))completion { completion(); }
@end

@implementation WAICEFBrowser
- (nullable instancetype)initPopupWithDelegate:(nullable id<WAICEFBrowserDelegate>)delegate { return nil; }
- (instancetype)initWithURL:(NSString *)url delegate:(id<WAICEFBrowserDelegate>)delegate { return nil; }
- (BOOL)isCreated { return NO; }
- (BOOL)isClosed { return YES; }
- (WAICEFHostView *)hostView { return [[WAICEFHostView alloc] initWithFrame:NSZeroRect]; }
- (void)loadURL:(NSString *)url {}
- (void)goBack {}
- (void)goForward {}
- (void)reload {}
- (void)stopLoad {}
- (void)startDownload:(NSString *)url {}
- (void)fetchImagePNG:(NSString *)url completion:(void (^)(NSData *_Nullable))completion { completion(nil); }
+ (void)cancelDownload:(uint32_t)identifier {}
- (void)cutSelection {}
- (void)copySelection {}
- (void)pasteClipboard {}
- (void)selectAllContent {}
- (void)park {}
- (BOOL)sendDevTools:(NSString *)json { return NO; }
- (void)close {}
@end

#endif
