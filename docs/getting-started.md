# Install focusnotes

Last Updated: 2026-12-29 (previous commit: `a4f0e72`)

On the [download page](https://github.com/zerodoxxx/focusnotes/releases/latest), look under **Assets**.
Save `SHA256SUMS.txt` in the same folder as the download for your computer.

## macOS

Requires macOS 14 Sonoma or later on Apple silicon.

1. Download the `.dmg`. Open Terminal in the download folder and run this command.

   ```sh
   shasum -a 256 --check --ignore-missing SHA256SUMS.txt
   ```

2. Continue only if the output shows your DMG filename followed by `OK`.
   Open the DMG, drag focusnotes to Applications and launch it.
3. The app is self-signed and Apple hasn't notarized it. If macOS blocks the first launch, click **Done**.
   In **System Settings → Privacy & Security**, find the focusnotes message and choose **Open Anyway**.
4. Follow the app's prompts. **Accessibility** lets focusnotes read selected text. **Screen Recording**
   lets you capture an area of the screen. Relaunch if macOS asks you to.

You can check permissions or choose **Check for Updates…** from the menu bar.

## Windows

Requires Windows 10 22H2 or Windows 11. Choose `x64` for Intel or AMD, or `arm64` for Windows on Arm.

1. Download the matching `Setup.exe` or portable ZIP.
2. Open PowerShell in the download folder. Substitute your filename if you chose a different package.

   ```powershell
   Get-FileHash .\focusnotes-win-x64-Setup.exe -Algorithm SHA256
   ```

3. Check that the hash matches the entry for your file in `SHA256SUMS.txt`. Stop if it differs.
   Run the installer, or extract the ZIP and launch focusnotes. The installer needs no administrator privileges.
4. Complete **Setup** to choose a notes folder and test your shortcuts. To reopen Setup, look for the
   focusnotes icon in the system tray. Windows may put it under **Show hidden icons**.

Unsigned builds can trigger a SmartScreen warning. If Smart App Control blocks the app, leave it blocked.
Keep Windows protections on. See [Microsoft's Smart App Control FAQ](https://support.microsoft.com/en-us/windows/security/threat-malware-protection/smart-app-control-frequently-asked-questions).

## Shortcuts

On a Mac, ⌥ means Option, ⇧ means Shift, ⌃ means Control and ⌘ means Command.

| Action | macOS | Windows |
| --- | --- | --- |
| Capture selected text | ⌥⇧C | Alt+Shift+Q |
| Capture an area | ⌥⇧S | Alt+Shift+G |
| Write a quick note | ⌥⇧N | Alt+Shift+W |
| Search | ⌥⇧F | Alt+Shift+F |
| Start or end a session | ⌥⇧A | Alt+Shift+A |
| Add a subheading | ⌥⇧H | Alt+Shift+H |
| Open the notes folder | ⌥⇧L | Alt+Shift+E |
| Capture selected text outside the session | ⌃⇧C | Ctrl+Shift+Q |
| Capture an area outside the session | ⌃⇧S | Ctrl+Shift+G |
| Write a quick note outside the session | ⌃⇧N | Ctrl+Shift+W |

Press **⌘Return** on Mac or **Ctrl+Enter** on Windows to save a quick note. **Esc** keeps the draft.
In search, the same save shortcut opens the Markdown file. Press **Enter** to copy the selected result.

Press the capture shortcut again while the confirmation is visible to pick another note.
The outside-session shortcuts let you save elsewhere without ending the session.

For a shortcut to a specific folder, open **Folder Shortcuts…** in the Mac menu bar or
**Settings → Folder Shortcuts** in the Windows tray. You can set up to 20 shortcuts for quick notes
or sessions. Windows also lets you change the defaults under **Settings → Shortcuts**.

## Your notes

The default folder is `Documents/focusnotes`. To use an existing folder, select **Choose Notes Folder…**
during setup or from the menu bar or tray. Restart after a change made from the menu.
Your old notes stay where they are. Each folder keeps its own drafts, sessions, pins and search index.

Keyword search works immediately. To search by meaning, choose **Enable Semantic Search…** and
download the [local models](semantic-search.md). The download is about 492 MB on macOS or 455 MB on Windows.

See the [reference](reference.md) for source links, note paths and session controls.
