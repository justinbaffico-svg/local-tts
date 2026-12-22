# Future Background Input Channel (Design Exploration)

> **Status note (v2):** Option 1 below (kernel-watched `0700` inbox directory via `kqueue`) is now **implemented** in LocalTTS v2 (`BackgroundInboxChannel` + `local-tts-cli`, disabled by default, routing to `PlaybackCoordinator.speakExternal`). This document is kept as the original v1 design rationale.

> **Original v1 scope note:** This is **not** implemented in V1. It documents deliberate-push options so an agent such as Skydive can send brief text updates to `Local TTS` **without switching apps** and **without reading the screen, OCR, or Accessibility scraping of other apps**.

## Privacy & UX Design Principles

1. **Deliberate push only:** Skydive explicitly writes or sends the exact text to speak. `Local TTS` never captures screenshots, never runs OCR, never inspects other apps' UI trees, and never opens the microphone.
2. **Zero idle polling:** Prefer kernel-event mechanisms (`kqueue` / `DispatchSource`) or explicit IPC over tight polling loops so idle CPU stays near 0%.
3. **No open network ports:** Keep everything local to the current macOS user session (filesystem permissions or `0600` Unix domain socket — no HTTP listener required).
4. **Opt-in & visible controls:** The regular window UI remains available so the user can change **Engine**, **Voice**, and **Speed**, press **Stop**, or toggle the listener off at any time.

## Candidate Designs

### 1. Recommended — Kernel-Watched Inbox Directory (`DispatchSourceFileSystemObject`)

- **Path:** `~/Library/Application Support/LocalTTS/inbox/` (mode `0700`)
- **Protocol:** Skydive writes UTF-8 text to a temporary hidden file (e.g. `.msg-123.tmp`) and atomically renames it to `0001-update.txt` (or `<timestamp>-<seq>.txt`). Optionally support `.json` (`{"text": "...", "speed": 1.15, "interrupt": true}`).
- **How `Local TTS` watches it:** Opens the directory descriptor with `O_EVTONLY` and registers a `DispatchSource.makeFileSystemObjectSource(fileDescriptor:eventMask:.write, queue:)` (`kqueue` `EVFILT_VNODE`).
- **Behavior:**
  - Kernel wakes the app only when a file is created/renamed into the inbox (**0% idle CPU**).
  - Ignores dot-files (`.tmp`) so partial writes are never spoken.
  - Processes files in sorted filename order (FIFO), deletes or moves them to `processed/` immediately after reading, and calls `PlaybackCoordinator.speak(_:)`.
  - If the user clicks **Stop**, drains or pauses the active item cleanly.
- **Pros:** Trivial for any agent or shell script (`cat > .tmp && mv .tmp msg.txt`), zero sockets or daemons, survives transient timing cleanly, easy to audit.
- **Cons:** Leaves brief files on disk unless unlinked immediately after reading (can optionally unlink right after reading bytes into memory).

### 2. Local Unix Domain Socket (`0600`)

- **Path:** `~/Library/Application Support/LocalTTS/speak.sock` (mode `0600`, inside a `0700` dir)
- **Protocol:** Newline-delimited JSON, e.g.:
  ```json
  {"text": "Build finished.", "speed": 1.15, "voice": "en_US-ljspeech-medium", "interrupt": true}
  ```
- **Pros:** Instant in-memory delivery (text never touches disk), strict user-only permissions, no TCP port or firewall prompt, supports backpressure/ACK responses (`{"ok": true, "id": "..."}`).
- **Cons:** Requires `Local TTS` to be running when Skydive connects (or pairing with a tiny CLI helper that launches it).

### 3. Background URL Scheme (`open -g`) & macOS Services (`NSServices`)

- **URL scheme:** `open -g "localtts://speak?text=Build%20finished"` — the `-g` flag tells macOS **not** to bring the app to the foreground.
- **macOS Service:** Registers "Speak with Local TTS" for selected text in any app.
- **Pros:** Zero background listener needed; macOS routes the request only when invoked.
- **Cons:** URL length limits for long replies; URL encoding overhead; harder to pass structured options cleanly than an inbox file or Unix socket; `open -g` still routes through LaunchServices.

### 4. Why Clipboard Monitoring Is *Not* Recommended by Default

- Requires polling `NSPasteboard.general.changeCount` on a timer (wakes CPU repeatedly even when idle).
- High accidental-disclosure risk: anything the user copies (passwords, API tokens, URLs, private messages) would be spoken aloud unless tagged with a sentinel prefix or gated by a strict mode.
- Can conflict with the user's normal copy/paste workflow when working in Blender, Premiere Pro, or a browser.

## Integration Hook (Already Prepared in V1)

`PlaybackCoordinator` lives on `@MainActor` and already exposes `speak(_ text: String)`, `stop()`, `selectedEngineID`, `selectedVoiceID`, and `speed`. A future opt-in ingress source plugs directly into it without touching the TTS engine or audio playback layers:

```swift
public protocol TextIngressSource: AnyObject, Sendable {
    var id: String { get }
    var isRunning: Bool { get }
    func start(onText: @escaping @Sendable (IncomingSpeechRequest) -> Void) throws
    func stop()
}

public struct IncomingSpeechRequest: Sendable {
    public let text: String
    public let interrupt: Bool
    public let speedOverride: Double?
    public let voiceIDOverride: String?
}
```

When disabled (default in V1), no `TextIngressSource` is started, no background helper or launch agent is installed, and idle resource usage remains strictly that of the sleeping AppKit window.
