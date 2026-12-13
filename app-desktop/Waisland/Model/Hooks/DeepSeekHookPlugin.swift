import CryptoKit
import Foundation

/// WAI 自带的 DeepSeek Harness 插件源码:只用 Node 内置模块,不依赖 Harness 的任何包,桌面版与命令行版都能加载。
/// 只观察:会话开始、提交、工具前后、停下各往 WAI 的 hook socket 写一行,行格式与 `wai-hook` 一致;不改变 Harness 的任何决定。
enum DeepSeekHookPlugin {
    /// 文件名带内容摘要:Harness 按路径缓存模块,内容变了换个名字它才会重新加载
    static var version: String {
        SHA256.hash(data: Data(source.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static let packageJSON = #"{"name":"wai-dsh-plugin","private":true,"type":"module"}"# + "\n"

    static let source = #"""
    // WAI hooks for DeepSeek Harness. Written by WAI; reinstall from WAI's settings instead of editing.
    // Observe-only: reports session lifecycle and tool steps to WAI's local hook socket, never changes a decision.
    import { connect } from 'node:net'
    import { homedir } from 'node:os'
    import { join } from 'node:path'

    export const name = 'wai-hooks'

    const socketPath = process.env.WAI_HOOK_SOCKET || join(homedir(), '.wai', 'run', 'hooks.sock')
    const summaryKeys = ['command', 'file_path', 'notebook_path', 'path', 'pattern', 'url', 'query', 'description']

    function clip(text, limit) {
      const flat = String(text).replace(/\s+/g, ' ').trim()
      return flat.length > limit ? flat.slice(0, limit - 1) + '…' : flat
    }

    function summarize(input) {
      if (typeof input === 'string') return input ? clip(input, 160) : undefined
      if (!input || typeof input !== 'object') return undefined
      for (const key of summaryKeys) {
        const value = input[key]
        if (typeof value === 'string' && value) return clip(value, 160)
        if (Array.isArray(value) && value.length) return clip(value.join(' '), 160)
      }
      return undefined
    }

    function promptText(messages) {
      const parts = []
      for (const message of messages || []) {
        const content = message && message.content
        if (typeof content === 'string') parts.push(content)
        else if (Array.isArray(content)) {
          for (const block of content) if (block && block.type === 'text' && block.text) parts.push(block.text)
        }
      }
      return parts.length ? clip(parts.join(' '), 500) : undefined
    }

    function report(event, agent, extra) {
      const header = agent && agent.session && agent.session.header
      if (!header || !header.id) return
      const line = JSON.stringify({
        v: 1,
        source: 'deepseek',
        event,
        session_id: header.id,
        cwd: header.cwd || undefined,
        bundle_id: process.env.__CFBundleIdentifier || undefined,
        pid: process.pid,
        ts: Date.now(),
        ...extra,
      }) + '\n'
      try {
        const socket = connect(socketPath)
        socket.setTimeout(1000, () => socket.destroy())
        socket.on('error', () => {})
        socket.end(line)
      } catch {}
    }

    export function apply(ctx) {
      ctx.on('agent/created', (event) => {
        const source = event && event.source
        report('SessionStart', event && event.agent, { session_source: typeof source === 'string' ? source : undefined })
      })
      ctx.on('agent/pre-step', (step, next) => {
        if (step && step.messages && step.messages.length) {
          report('UserPromptSubmit', step.agent, { prompt: promptText(step.messages) })
        }
        return next()
      })
      ctx.on('tools/pre-execute', (exec, next) => {
        report('PreToolUse', exec && exec.agent, { tool_name: exec && exec.name, tool_summary: summarize(exec && exec.arguments) })
        return next()
      })
      ctx.on('tools/post-execute', (exec, result, next) => {
        report('PostToolUse', exec && exec.agent, { tool_name: exec && exec.name, tool_summary: summarize(exec && exec.arguments) })
        return next()
      })
      ctx.on('agent/turn-stopping', (event) => {
        report('Stop', event && event.agent)
      })
    }
    """# + "\n"
}
