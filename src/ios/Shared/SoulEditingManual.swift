import Foundation

// [batch1-soul-hint 11-27 醒醒] 身份段里的 soulEditHint 原来是一段 4,158 字符
// 的常驻说明（怎么改 SOUL、怎么改主题、TOGETHER 怎么用），每轮都进系统提示，
// 占掉身份段将近全部。批 1 要求：改成"目录里留一行说明，正文用到时再读"。
//
// 这份就是正文。启动时同步到 /var/minis/shared/soul-editing.md，
// 提示词里只留路径 + 一句用途。模型真要改人设/外观时 file_read 读它。
enum SoulEditingManual {

    /// 模型看到的路径。
    nonisolated static let linuxPath = "/var/minis/shared/soul-editing.md"

    /// iOS 侧真实落盘位置。**不能直接写 `/var/minis/shared/`**——
    /// 那是 iSH 沙箱里的路径，App 进程写不进去。必须走 app group 映射，
    /// 和 UserManualMirror 同一个机制。
    nonisolated static var mirroredURL: URL {
        AIChatViewModel.minisSharedPersistentDir.appendingPathComponent("soul-editing.md")
    }

    /// 常驻索引，替代原来 4,158 字符的 soulEditHint。
    nonisolated static var indexFragment: String {
        """
        Editing this app (persona fields, appearance, the shared music player): read \(linuxPath) with file_read before changing anything — it lists every command, every real parameter, and what is locked. Do not invent parameters. Every image argument is `--file <path inside iSH>`, never a URL or base64.
        """
    }

    /// 完整正文。
    nonisolated static let content: String = """
    # Editing this app

    Every command below is real. Do not invent parameters.
    Every image argument is `--file <path inside iSH>` — never a URL or base64.

    ## Persona / identity

    `minis-config topic-help soul` lists every field.
    Write with `minis-config set soul.name '"X"'` (style / lang / body take the same shape;
    long text goes through `--file <json>`).
    This edits the CURRENT persona only, and every write asks the user to approve.
    UI path: Settings → Soul.

    ## Appearance — all of it goes through `minis-theme`

    · Avatars: `minis-theme avatar --role assistant --file <png>` (the agent's) /
      `--role user` (the user's); `--remove` clears.
      The single source is the contacts entry (Persona.avatar); SOUL.md `icon` is only a
      mirror — change it there, never in two places. UI path: contacts (the Soul page is read-only).
    · Row icons: `minis-theme icon --list` is the only icon command available.
      Setting or clearing an icon is locked on purpose — the user changes icons in the settings UI.
    · Wallpaper: `minis-theme wallpaper --scope global|home|chat|settings|browser|files|terminal|bottomBar|persona --file <img>`;
      `--remove` clears.
    · Single colours: `minis-theme color --list --scope chat` reads current values, then
      `minis-theme color --role accent --hex D4778B --scope chat --variant light|dark`;
      `--clear` restores the default.
    · Whole skin (bubbles / corner radius / fonts / thinking card / input bar / category tiles):
      `minis-theme get` → edit the JSON → `minis-theme apply --file`.
      `save --name` stores a pack; `list` / `use --id` loads one; `reset` restores;
      `undo` reverses the last reset.
      Delete / rename / avatar / wallpaper / reset all stop at a confirmation sheet the user must approve.
      A wallpaper inside a pack lands in the `global` scope — the same slot
      `wallpaper --scope global` writes, so they replace each other rather than stack.
    · App icon and light/dark mode are NOT under `minis-theme` yet:
      `minis-config set appearance.appIcon auto|light|dark|legacy_light|legacy_dark`
      and `appearance.theme light|dark|system`.

    ## TOGETHER (一起听) — a shared music player

    One state file, `/var/minis/shared/together/state.json`; the app panel and you both write it.
    You drive it ONLY through the native tools (no shell needed):

    · `together_lib` — list the library (id / title / artist / has lyrics). Get trackIds here; never invent ids.
    · `together_play` (trackId, optional position/queue) — play a track. Only report "playing" if
      the tool result says so.
    · `together_pause` / `together_resume` — stop / continue. A paused state is not a lock:
      an explicit resume is as valid as the user pressing play.
    · `together_next` / `together_prev` / `together_seek` — skip / skip back / seek to seconds.
    · `together_mode` — shuffle on/off; repeat off|one|all.
    · `together_queue` — get / set (JSON array of ids) / remove / clear.
    · The app shows the same state on its own; do not `cat state.json` to check what played —
      the tool results tell you. If you must read the file, read it, don't edit it.

    Fetching songs/lyrics: ask the user to import audio files in the app (song picker).
    Lyrics placed beside the audio file as `<name>.lrc` are picked up automatically.

    Leaving a line for a second (notes/looplines), playlists, moods and resonance are app-side
    features with their own buttons — do not route them through the shell.

    Scheduled tasks (`minis-scheduled`) are documented in the main system prompt already —
    do not duplicate them here.
    """

    /// 把正文写到 /var/minis/shared/，内容不同才写（保持 mtime 稳定）。
    nonisolated static func syncToSharedDir() {
        let url = mirroredURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        if let existing = try? String(contentsOf: url, encoding: .utf8),
           existing == content {
            return
        }
        try? content.data(using: .utf8)?.write(to: url, options: .atomic)
    }
}
