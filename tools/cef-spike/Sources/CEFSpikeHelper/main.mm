// CEF 子进程(GPU、渲染、网络等):先进沙盒,再加载框架,交给 CefExecuteProcess。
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
