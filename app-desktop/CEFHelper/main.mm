// 内置浏览器的 Chromium 子进程(GPU、渲染、网络等)。build-app.sh 把它复制成
// Contents/Frameworks/WAI Helper*.app 五个包。先进沙盒,再加载框架,交给 CefExecuteProcess。
#if __has_include("include/cef_app.h")
#include "include/cef_app.h"
#include "include/cef_sandbox_mac.h"
#include "include/wrapper/cef_library_loader.h"

#include <cstring>

int main(int argc, char *argv[]) {
  bool noSandbox = false;
  for (int i = 1; i < argc; i++)
    if (strcmp(argv[i], "--no-sandbox") == 0) noSandbox = true;
  CefScopedSandboxContext sandboxContext;
  if (!noSandbox && !sandboxContext.Initialize(argc, argv)) return 1;

  CefScopedLibraryLoader libraryLoader;
  if (!libraryLoader.LoadInHelper()) return 1;

  CefMainArgs mainArgs(argc, argv);
  return CefExecuteProcess(mainArgs, nullptr, nullptr);
}
#else
// 没带 CEF 的构建:不会被打进包,这里只为能编过
int main() { return 1; }
#endif
