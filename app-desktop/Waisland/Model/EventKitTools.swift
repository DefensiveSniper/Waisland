import Foundation

/// 日历与提醒事项的 MCP 工具面:schema 定义 + 分发到 EventKitService。
enum EventKitTools {

    static func call(_ name: String, _ args: [String: Any]) async -> EventKitService.Outcome? {
        let a = ToolArgs(args)
        let ek = EventKitService.shared
        switch name {
        case "list_calendars": return await ek.listCalendars()
        case "list_events": return await ek.listEvents(a)
        case "add_event": return await ek.addEvent(a)
        case "update_event": return await ek.updateEvent(a)
        case "delete_event": return await ek.deleteEvent(a)
        case "list_reminders": return await ek.listReminders(a)
        case "add_reminder": return await ek.addReminder(a)
        case "update_reminder": return await ek.updateReminder(a)
        case "complete_reminders": return await ek.completeReminders(a)
        case "delete_reminders": return await ek.deleteReminders(a)
        default: return nil
        }
    }

    // MARK: - 共用参数

    private static let timeNote = "本地时间 YYYY-MM-DDThh:mm（如 2026-06-10T15:00），只写日期 YYYY-MM-DD 表示全天或当天"

    private static let recurrence: [String: Any] = [
        "type": "object",
        "description": "重复规则；改已有项时传 {\"frequency\":\"none\"} 取消重复",
        "properties": [
            "frequency": ["type": "string", "enum": ["daily", "weekly", "monthly", "yearly", "none"]],
            "interval": ["type": "integer", "description": "每隔几个周期，默认 1"],
            "days_of_week": ["type": "array", "items": ["type": "string"],
                             "description": "weekly / monthly 用：mon…sun；monthly 可带序号，如 2tue = 第二个周二，-1fri = 最后一个周五"],
            "days_of_month": ["type": "array", "items": ["type": "integer"], "description": "monthly 用：1–31，-1 为最后一天"],
            "months": ["type": "array", "items": ["type": "integer"], "description": "yearly 用：1–12"],
            "until": ["type": "string", "description": "重复到哪天为止 YYYY-MM-DD（含当天），与 count 二选一"],
            "count": ["type": "integer", "description": "一共重复几次，与 until 二选一"],
        ],
        "required": ["frequency"],
    ]

    private static func prop(_ type: String, _ desc: String) -> [String: Any] { ["type": type, "description": desc] }
    private static func ints(_ desc: String) -> [String: Any] { ["type": "array", "items": ["type": "integer"], "description": desc] }

    private static func schema(_ props: [String: Any], required: [String] = []) -> [String: Any] {
        var s: [String: Any] = ["type": "object", "additionalProperties": false, "properties": props]
        if !required.isEmpty { s["required"] = required }
        return s
    }

    private static let eventFields: [String: Any] = [
        "title": prop("string", "标题"),
        "start": prop("string", "开始，" + timeNote),
        "end": prop("string", "结束，格式同 start；不传则定时日程 +1 小时、全天日程为当天"),
        "all_day": prop("boolean", "是否全天；不传时 start 只写日期即为全天"),
        "calendar": prop("string", "日历名称或 id；不传用默认日历"),
        "location": prop("string", "地点"),
        "notes": prop("string", "备注"),
        "url": prop("string", "链接"),
        "alarms": ints("开始前多少分钟提醒，如 [15, 1440]；[] 为不提醒"),
        "recurrence": recurrence,
    ]

    private static let eventTarget: [String: Any] = [
        "event_id": prop("string", "list_events 返回的 id"),
        "occurrence": prop("string", "重复日程的某一次：传 list_events 返回的该次 start"),
        "span": ["type": "string", "enum": ["this", "future", "all"],
                 "description": "重复日程的作用范围：this 仅这一次（默认），future 这次及以后（需 occurrence），all 整个系列"],
    ]

    private static let reminderFields: [String: Any] = [
        "title": prop("string", "标题"),
        "due": prop("string", "到期时间，" + timeNote),
        "list": prop("string", "提醒事项列表名称或 id；不传用默认列表"),
        "notes": prop("string", "备注"),
        "url": prop("string", "链接"),
        "priority": ["type": "string", "enum": ["high", "medium", "low", "none"]],
        "alarms": ints("到期前多少分钟提醒，如 [0, 30]；不传时带具体时间的 due 默认准点提醒，[] 为不提醒"),
        "recurrence": recurrence,
    ]

    private static let unsupported = "EventKit 做不到的（邀请参与者、提醒的标签 / 旗标 / 子任务）直接如实告诉用户不支持，不要用 launchd / cron / 定时脚本去模拟。"

    // MARK: - 工具定义

    static let definitions: [[String: Any]] = [
        ["name": "list_calendars", "annotations": MCPAnnotations.readOnlyTool,
         "description": "列出本机全部日历和提醒事项列表（名称、id、是否可写、哪个是默认）。",
         "inputSchema": schema([:])],
        ["name": "list_events", "annotations": MCPAnnotations.readOnlyTool,
         "description": "查询本机「日历」里的日程（EventKit，含 iCloud / Exchange 等已同步账户），返回 id、起止时间、日历、地点、备注、重复规则、提醒、参与者。重复日程按每一次分别列出，各次 id 相同、start 不同。",
         "inputSchema": schema([
            "start": prop("string", "起点，" + timeNote + "；默认今天 0 点"),
            "end": prop("string", "终点，只写日期时包含当天；默认 start 起 7 天，最多 4 年"),
            "calendar": prop("string", "只看某个日历（名称或 id）"),
            "query": prop("string", "按标题 / 地点 / 备注筛选的关键词"),
            "limit": prop("integer", "最多返回几条，默认 100，最多 500"),
         ])],
        ["name": "add_event", "annotations": MCPAnnotations.safeWriteTool,
         "description": "在本机「日历」里新建日程，可设全天、地点、备注、链接、提醒、重复规则、目标日历。" + unsupported,
         "inputSchema": schema(eventFields, required: ["title", "start"])],
        ["name": "update_event", "annotations": MCPAnnotations.destructiveTool,
         "description": "修改已有日程，只改传了的字段（location / notes / url 传空串即清空）。先用 list_events 拿 event_id；重复日程用 occurrence + span 指定改哪几次。" + unsupported,
         "inputSchema": schema(eventTarget.merging(eventFields) { a, _ in a }, required: ["event_id"])],
        ["name": "delete_event", "annotations": MCPAnnotations.destructiveTool,
         "description": "删除日程。重复日程用 occurrence + span 指定删哪几次。",
         "inputSchema": schema(eventTarget, required: ["event_id"])],
        ["name": "list_reminders", "annotations": MCPAnnotations.readOnlyTool,
         "description": "查询本机「提醒事项」，返回 id、标题、列表、到期、优先级、备注、重复规则、提醒时间、完成状态。默认只列未完成的。",
         "inputSchema": schema([
            "status": ["type": "string", "enum": ["incomplete", "completed", "all"], "description": "默认 incomplete"],
            "list": prop("string", "只看某个列表（名称或 id）"),
            "due_after": prop("string", "只看到期时间不早于此的，" + timeNote),
            "due_before": prop("string", "只看到期时间早于此的（含已逾期），只写日期时包含当天"),
            "completed_after": prop("string", "status 为 completed / all 时，只看此后完成的"),
            "query": prop("string", "按标题 / 备注筛选的关键词"),
            "limit": prop("integer", "最多返回几条，默认 100，最多 500"),
         ])],
        ["name": "add_reminder", "annotations": MCPAnnotations.safeWriteTool,
         "description": "在本机「提醒事项」里新建提醒，可设到期时间、列表、优先级、备注、链接、提醒时间、重复规则。" + unsupported,
         "inputSchema": schema(reminderFields, required: ["title"])],
        ["name": "update_reminder", "annotations": MCPAnnotations.destructiveTool,
         "description": "修改已有提醒，只改传了的字段（due / notes / url 传空串即清空，completed 可标记完成或取消完成）。先用 list_reminders 拿 reminder_id。" + unsupported,
         "inputSchema": schema(["reminder_id": prop("string", "list_reminders 返回的 id"),
                                "completed": prop("boolean", "标记完成 / 未完成")]
                                .merging(reminderFields) { a, _ in a }, required: ["reminder_id"])],
        ["name": "complete_reminders", "annotations": MCPAnnotations.destructiveTool,
         "description": "把提醒标记为完成。优先传 ids；没有 id 时按 title 精确匹配未完成的提醒，before 只处理到期早于该时间的。",
         "inputSchema": schema([
            "ids": ["type": "array", "items": ["type": "string"], "description": "list_reminders 返回的 id"],
            "title": prop("string", "标题，精确匹配"),
            "before": prop("string", "配合 title：只处理到期早于此的，只写日期时包含当天"),
         ])],
        ["name": "delete_reminders", "annotations": MCPAnnotations.destructiveTool,
         "description": "删除提醒。优先传 ids；没有 id 时按 title 精确匹配未完成的提醒，before 只删到期早于该时间的。",
         "inputSchema": schema([
            "ids": ["type": "array", "items": ["type": "string"], "description": "list_reminders 返回的 id"],
            "title": prop("string", "标题，精确匹配"),
            "before": prop("string", "配合 title：只删到期早于此的，只写日期时包含当天"),
         ])],
    ]
}
