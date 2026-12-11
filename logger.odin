package obolt

import "core:fmt"

// Log_Level classifies logger messages, mirroring bbolt's level split.
Log_Level :: enum {
    Debug,
    Info,
    Warning,
    Error,
    Fatal,
    Panic,
}

// Logger records messages through a function pointer. A nil write proc
// discards every message, which disables logging entirely.
Logger :: struct {
    write:     proc(user_data: rawptr, level: Log_Level, msg: string),
    user_data: rawptr,
}

// logger_stderr writes one message to stderr with a level header.
logger_stderr :: proc(user_data: rawptr, level: Log_Level, msg: string) {
    prefix: string
    switch level {
    case .Debug:   prefix = "DEBUG"
    case .Info:    prefix = "INFO"
    case .Warning: prefix = "WARN"
    case .Error:   prefix = "ERROR"
    case .Fatal:   prefix = "FATAL"
    case .Panic:   prefix = "PANIC"
    }
    fmt.eprintf("{}: {}\n", prefix, msg)
}

// logger_default returns the default stderr logger.
logger_default :: #force_inline proc "contextless" () -> Logger {
    return Logger{write = logger_stderr}
}

// logger_enabled reports whether lg records anything.
logger_enabled :: #force_inline proc "contextless"(lg: Logger) -> bool {
    return lg.write != nil
}

// logger_logf formats and records a message when the logger is enabled.
logger_logf :: proc(lg: Logger, level: Log_Level, format: string, args: ..any) {
    if lg.write == nil {
        return
    }
    lg.write(lg.user_data, level, fmt.aprintf(format, ..args))
}