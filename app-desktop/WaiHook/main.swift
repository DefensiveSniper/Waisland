import Foundation

// 外部智能体 hook 的上报入口:只观察、不裁决。stdout 永不输出,任何路径都以 0 退出,
// 宿主把 stdout/退出码当作决定,这里一旦出声就会改变智能体自身的行为。
HookGuard.arm(deadlineMilliseconds: 900)

if let source = HookArguments.source(CommandLine.arguments) {
    let input = StdinReader.readAll(capBytes: 1 << 20)
    let env = ProcessInfo.processInfo.environment
    if let line = HookPayload.line(source: source, input: input.bytes,
                                   truncated: input.truncated, env: env) {
        SocketSender.send(line, to: SocketSender.socketPath(env: env), budgetMilliseconds: 800)
    }
}
exit(0)
