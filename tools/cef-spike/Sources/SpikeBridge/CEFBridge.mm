// CEF 宿主:外部消息泵、一个 Alloy 风格浏览器、进程内 DevTools 通道(不开远程调试端口)。
#import "CEFBridge.h"

#include <atomic>

#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/wrapper/cef_library_loader.h"

// MARK: NSApplication 子类

@interface CEFSpikeApplication () <CefAppProtocol> {
  BOOL handlingSendEvent_;
}
@end

@implementation CEFSpikeApplication
- (BOOL)isHandlingSendEvent { return handlingSendEvent_; }
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent { handlingSendEvent_ = handlingSendEvent; }
- (void)sendEvent:(NSEvent *)event {
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}
@end

// MARK: 输出

static CEFHostEmit gEmit;

static void Emit(NSString *kind, NSString *payload) {
  CEFHostEmit emit = gEmit;
  if (!emit) return;
  if ([NSThread isMainThread]) emit(kind, payload);
  else dispatch_async(dispatch_get_main_queue(), ^{ emit(kind, payload); });
}

static NSString *JSONString(NSDictionary *dict) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
  return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}";
}

static NSString *NS(const CefString &s) { return [NSString stringWithUTF8String:s.ToString().c_str()]; }

// MARK: 外部消息泵

static std::atomic<bool> gPumping{false};
static NSTimer *gFallbackTimer;

static void DoWork() {
  if (gPumping.exchange(true)) return;  // CefDoMessageLoopWork 不可重入
  CefDoMessageLoopWork();
  gPumping = false;
}

static void ScheduleWork(int64_t delay_ms) {
  int64_t delay = delay_ms < 0 ? 0 : delay_ms;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ DoWork(); });
}

// MARK: CefApp

class SpikeApp : public CefApp, public CefBrowserProcessHandler {
 public:
  explicit SpikeApp(bool mockKeychain) : mockKeychain_(mockKeychain) {}
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  void OnBeforeCommandLineProcessing(const CefString &process_type,
                                     CefRefPtr<CefCommandLine> command_line) override {
    if (!process_type.empty()) return;
    if (mockKeychain_) command_line->AppendSwitch("use-mock-keychain");
  }
  void OnScheduleMessagePumpWork(int64_t delay_ms) override { ScheduleWork(delay_ms); }

 private:
  bool mockKeychain_;
  IMPLEMENT_REFCOUNTING(SpikeApp);
};

// MARK: CefClient

class SpikeClient : public CefClient,
                    public CefLifeSpanHandler,
                    public CefDisplayHandler,
                    public CefLoadHandler,
                    public CefDevToolsMessageObserver {
 public:
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    browser_ = browser;
    registration_ = browser->GetHost()->AddDevToolsMessageObserver(this);
    Emit(@"ready", JSONString(@{@"id" : @(browser->GetIdentifier())}));
  }

  // 默认 false 会给浏览器所在的顶层窗口发 performClose:(会把宿主窗口关掉),
  // 浏览器要等视图层级拆掉才销毁。这里自己拆:把浏览器视图从父视图摘下释放,不碰宿主窗口。
  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    NSView *view = (__bridge NSView *)browser->GetHost()->GetWindowHandle();
    dispatch_async(dispatch_get_main_queue(), ^{ [view removeFromSuperview]; });
    return true;
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    registration_ = nullptr;
    browser_ = nullptr;
    if (onClosed_) {
      void (^done)(void) = onClosed_;
      onClosed_ = nil;
      done();
    }
  }

  bool OnConsoleMessage(CefRefPtr<CefBrowser> browser, cef_log_severity_t level, const CefString &message,
                        const CefString &source, int line) override {
    Emit(@"console", JSONString(@{@"source" : NS(source), @"message" : NS(message)}));
    return true;
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int httpStatusCode) override {
    Emit(@"load", JSONString(@{@"main" : @(frame->IsMain()), @"url" : NS(frame->GetURL()),
                               @"status" : @(httpStatusCode)}));
  }

  bool OnDevToolsMessage(CefRefPtr<CefBrowser> browser, const void *message, size_t message_size) override {
    NSString *text = [[NSString alloc] initWithBytes:message length:message_size encoding:NSUTF8StringEncoding];
    Emit(@"cdp", text ?: @"{}");
    return true;  // 已处理,不再拆成 OnDevToolsMethodResult / OnDevToolsEvent
  }

  CefRefPtr<CefBrowser> browser() { return browser_; }
  void CloseThen(void (^done)(void)) {
    if (!browser_) { done(); return; }
    onClosed_ = [done copy];
    browser_->GetHost()->CloseBrowser(true);
  }

 private:
  CefRefPtr<CefBrowser> browser_;
  CefRefPtr<CefRegistration> registration_;
  void (^onClosed_)(void) = nil;
  IMPLEMENT_REFCOUNTING(SpikeClient);
};

// MARK: CEFHost

@implementation CEFHostOptions
@end

static CefScopedLibraryLoader *gLoader;
static CefRefPtr<SpikeClient> gClient;

@implementation CEFHost

+ (BOOL)loadFramework {
  if (gLoader) return YES;
  gLoader = new CefScopedLibraryLoader();
  return gLoader->LoadInMain();
}

+ (BOOL)startWithOptions:(CEFHostOptions *)options emit:(CEFHostEmit)emit {
  gEmit = [emit copy];
  NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
  int argc = (int)args.count;
  char **argv = (char **)calloc(argc + 1, sizeof(char *));
  for (int i = 0; i < argc; i++) argv[i] = strdup(args[i].UTF8String);
  CefMainArgs mainArgs(argc, argv);

  CefSettings settings;
  settings.no_sandbox = !options.sandbox;
  settings.external_message_pump = true;
  settings.remote_debugging_port = 0;  // 不开端口:DevTools 只走进程内通道
  settings.persist_session_cookies = true;
  settings.log_severity = LOGSEVERITY_WARNING;
  NSString *root = options.rootCachePath;
  CefString(&settings.root_cache_path) = root.UTF8String;
  CefString(&settings.cache_path) = [root stringByAppendingPathComponent:@"Default"].UTF8String;
  CefString(&settings.log_file) = [root stringByAppendingPathComponent:@"cef.log"].UTF8String;
  if (options.keychainService.length) CefString(&settings.keychain_service_name) = options.keychainService.UTF8String;
  if (options.keychainAccount.length) CefString(&settings.keychain_account_name) = options.keychainAccount.UTF8String;

  CefRefPtr<SpikeApp> app = new SpikeApp(options.mockKeychain);
  if (!CefInitialize(mainArgs, settings, app.get(), nullptr)) return NO;

  // 兜底:OnScheduleMessagePumpWork 之外每 1/30 秒也泵一次(cefclient 的外部泵也这样做)
  gFallbackTimer = [NSTimer timerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer *_) { DoWork(); }];
  [[NSRunLoop mainRunLoop] addTimer:gFallbackTimer forMode:NSRunLoopCommonModes];
  return YES;
}

+ (void)createBrowserInView:(NSView *)parent url:(NSString *)url {
  gClient = new SpikeClient();
  CefWindowInfo info;
  NSRect b = parent.bounds;
  info.SetAsChild((__bridge void *)parent, CefRect(0, 0, (int)b.size.width, (int)b.size.height));
  info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  CefBrowserSettings browserSettings;
  CefBrowserHost::CreateBrowser(info, gClient, url.UTF8String, browserSettings, nullptr, nullptr);
}

+ (NSView *)browserView {
  if (!gClient || !gClient->browser()) return nil;
  return (__bridge NSView *)gClient->browser()->GetHost()->GetWindowHandle();
}

+ (BOOL)sendDevTools:(NSString *)json {
  if (!gClient || !gClient->browser()) return NO;
  const char *bytes = json.UTF8String;
  return gClient->browser()->GetHost()->SendDevToolsMessage(bytes, strlen(bytes));
}

+ (void)loadURL:(NSString *)url {
  if (gClient && gClient->browser()) gClient->browser()->GetMainFrame()->LoadURL(url.UTF8String);
}

+ (void)setBrowserHidden:(BOOL)hidden {
  if (gClient && gClient->browser()) gClient->browser()->GetHost()->WasHidden(hidden);
}

+ (void)shutdown:(void (^)(void))done {
  void (^finish)(void) = ^{
    // 关浏览器后再泵几轮,让 cookie 落盘,然后 CefShutdown
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      [gFallbackTimer invalidate];
      gFallbackTimer = nil;
      gClient = nullptr;
      CefShutdown();
      done();
    });
  };
  if (gClient) gClient->CloseThen(finish);
  else finish();
}

@end
