using System.IO;
using System.Diagnostics;
using System.Windows.Threading;
using CaptureApp.AppCore;
using CaptureApp.AppCore.Shell;
using CaptureApp.Core;
using CaptureApp.Overlay;
using CaptureApp.Platform;
using CaptureApp.Platform.Context;
using CaptureApp.Platform.Hotkeys;
using CaptureApp.Platform.Shell;
using CaptureApp.Platform.Tray;
using CaptureApp.Updates;

namespace CaptureApp.App;

internal sealed partial class AppController
{
    private IReadOnlyDictionary<HotkeyAction, KeyChord> Bindings { get; set; } = HotkeyDefaults.All;
    private readonly Dictionary<HotkeyAction, HotkeyRegistrationResult> failures = [];

    internal IReadOnlyDictionary<HotkeyAction, HotkeyRegistrationResult> ShortcutFailures => failures;

    private void LoadBindings()
    {
        try { Bindings = BindingStore.Load(); }
        catch (InvalidDataException error)
        {
            // A saved binding that fails validation falls back to the defaults; the file is left as written.
            log.Error($"Shortcut settings were invalid; using defaults: {error.Message}");
            Bindings = HotkeyDefaults.All;
        }
    }

    internal IReadOnlyList<string> FailedShortcutNames() => failures.Keys.Select(action => action.ToString()).ToArray();

    // Hotkeys. Callbacks arrive on the registrar's message thread, so each captures its context first.
    internal void RegisterHotkeys()
    {
        Hotkeys.UnregisterAll();
        if (quitting || !Setup.ConsentAnswered) return;
        failures.Clear();
        LoadBindings();
        var disabled = Settings.DisabledShortcuts;
        var handlers = new Dictionary<HotkeyAction, Action>
        {
            [HotkeyAction.CaptureSelection] = () => { var context = FrontmostContext.Capture(); dispatcher.BeginInvoke(() => Capture(CaptureTrigger.Selection, true, context)); },
            [HotkeyAction.CaptureArea] = () => { var context = FrontmostContext.Capture(); dispatcher.BeginInvoke(() => Capture(CaptureTrigger.Region, true, context)); },
            [HotkeyAction.CaptureSelectionOutsideSession] = () => { var context = FrontmostContext.Capture(); dispatcher.BeginInvoke(() => Capture(CaptureTrigger.Selection, true, context, outsideSession: true)); },
            [HotkeyAction.CaptureAreaOutsideSession] = () => { var context = FrontmostContext.Capture(); dispatcher.BeginInvoke(() => Capture(CaptureTrigger.Region, true, context, outsideSession: true)); },
            [HotkeyAction.SearchNotes] = () => dispatcher.BeginInvoke(OpenSearch),
            [HotkeyAction.ToggleSession] = () => dispatcher.BeginInvoke(ToggleSession),
            [HotkeyAction.WriteNote] = () => dispatcher.BeginInvoke(OpenNoteEditor),
            [HotkeyAction.WriteNoteOutsideSession] = () => dispatcher.BeginInvoke(() => OpenNoteEditor(null, outsideSession: true)),
            [HotkeyAction.AddSubheading] = () => dispatcher.BeginInvoke(OpenSubheading),
            [HotkeyAction.OpenNotesFolder] = () => dispatcher.BeginInvoke(OpenNotesFolder)
        };
        foreach (var (action, handler) in handlers)
        {
            if (disabled.Contains(HotkeyActionNames.Of(action))) { continue; }
            var chord = Bindings[action];
            if (!AltGrGuard.IsSafe(chord))
            {
                failures[action] = new HotkeyRegistrationResult(action, chord, false, 0,
                    "This combination types a letter on an installed keyboard layout (AltGr).");
                continue;
            }

            var result = Hotkeys.Register(action, chord, handler);
            if (!result.Succeeded) { failures[action] = result; log.Error($"Hotkey {action} {chord.DisplayString} failed ({result.Win32Error})"); }
        }

        RegisterFolderBindings();
        RefreshMenu();
        if (failures.Count > 0 || folderFailures.Count > 0)
        {
            Coordinator?.ShowToast(new(AppToastStyle.Warning, Strings.ShortcutsUnavailableTitle, Strings.ShortcutsUnavailableSubtitle, Duration: 6));
        }
    }

    private void InstallTray()
    {
        tray = new TrayIcon(id => dispatcher.BeginInvoke(() => OnMenu(id)), TrayIconAssets.FindDefault());
        tray.MenuDispatchFailed += error => log.Error($"Tray menu dispatch failed: {error.Message}");
    }

    internal void RefreshMenu()
    {
        if (tray is null || disposed) { return; }
        var entries = TrayMenuBuilder.Build(BuildMenuState());
        var items = entries.Select(ToTray).ToList();
        if (Setup.ConsentAnswered) items.Insert(0, FolderShortcutsMenu());
        tray.Menu = new TrayMenuModel(items);
        tray.SetAttention(Setup.NeedsAttention);
    }

    private static TrayMenuItem ToTray(MenuEntry entry) => entry.IsSeparator
        ? TrayMenuItem.Separator()
        : new TrayMenuItem(entry.Id, entry.Title, entry.Shortcut, entry.Enabled, entry.Checked, entry.Children?.Select(ToTray).ToArray());

    /// The command menu items that show a shortcut; the self-test checks the same list against the defaults.
    internal static readonly IReadOnlyList<(string MenuId, HotkeyAction Action)> ShortcutMenuItems =
    [
        (MenuIds.CaptureSelection, HotkeyAction.CaptureSelection),
        (MenuIds.CaptureArea, HotkeyAction.CaptureArea),
        (MenuIds.CaptureSelectionOutsideSession, HotkeyAction.CaptureSelectionOutsideSession),
        (MenuIds.CaptureAreaOutsideSession, HotkeyAction.CaptureAreaOutsideSession),
        (MenuIds.Search, HotkeyAction.SearchNotes),
        (MenuIds.Session, HotkeyAction.ToggleSession),
        (MenuIds.WriteNote, HotkeyAction.WriteNote),
        (MenuIds.WriteNoteOutsideSession, HotkeyAction.WriteNoteOutsideSession),
        (MenuIds.AddSubheading, HotkeyAction.AddSubheading),
        (MenuIds.OpenFolder, HotkeyAction.OpenNotesFolder)
    ];

    private MenuState BuildMenuState()
    {
        var bindings = ShortcutMenuItems.ToDictionary(item => item.MenuId, item => BindingText(item.Action));
        foreach (var action in failures.Keys)
        {
            var id = action switch
            {
                HotkeyAction.CaptureSelection => MenuIds.CaptureSelection,
                HotkeyAction.CaptureArea => MenuIds.CaptureArea,
                HotkeyAction.CaptureSelectionOutsideSession => MenuIds.CaptureSelectionOutsideSession,
                HotkeyAction.CaptureAreaOutsideSession => MenuIds.CaptureAreaOutsideSession,
                HotkeyAction.SearchNotes => MenuIds.Search,
                HotkeyAction.ToggleSession => MenuIds.Session,
                HotkeyAction.WriteNote => MenuIds.WriteNote,
                HotkeyAction.WriteNoteOutsideSession => MenuIds.WriteNoteOutsideSession,
                HotkeyAction.AddSubheading => MenuIds.AddSubheading,
                HotkeyAction.OpenNotesFolder => MenuIds.OpenFolder,
                _ => null
            };
            if (id is not null) bindings[id] = "";
        }

        return new MenuState(Setup.ConsentAnswered, Setup.AttentionCount, Coordinator?.ActiveSession?.Name, bindings, failures.Count + folderFailures.Count,
            CurrentSemanticMenu(), CurrentUpdateMenu());
    }

    private void OnMenu(string id)
    {
        if (quitting) { return; }
        if (id == FolderSettingsMenuId) { OpenSettings(3); return; }
        if (id.StartsWith(FolderMenuPrefix, StringComparison.Ordinal)
            && Guid.TryParse(id[FolderMenuPrefix.Length..], out var bindingId))
        {
            if (folderBindings.FirstOrDefault(binding => binding.Id == bindingId) is { } binding) RunFolderShortcut(binding);
            return;
        }
        switch (id)
        {
            case MenuIds.FinishSetup: OpenSetup(manual: true); break;
            case MenuIds.CaptureSelection: AfterMenu(() => _ = CaptureSelectionFromMenuAsync()); break;
            case MenuIds.CaptureArea: AfterMenu(() => Capture(CaptureTrigger.Region, false, FrontmostContext.Capture())); break;
            case MenuIds.CaptureSelectionOutsideSession: AfterMenu(() => _ = CaptureSelectionFromMenuAsync(outsideSession: true)); break;
            case MenuIds.CaptureAreaOutsideSession: AfterMenu(() => Capture(CaptureTrigger.Region, false, FrontmostContext.Capture(), outsideSession: true)); break;
            case MenuIds.Search: OpenSearch(); break;
            case MenuIds.Session: ToggleSession(); break;
            case MenuIds.ReviewCurrentSession:
                if (RequireConsent() && Coordinator.ActiveSession is { } current) OpenReview(current.NotePath);
                break;
            case MenuIds.ReviewSession: OpenReviewPicker(); break;
            case MenuIds.WriteNote: OpenNoteEditor(); break;
            case MenuIds.WriteNoteOutsideSession: OpenNoteEditor(null, outsideSession: true); break;
            case MenuIds.AddSubheading: OpenSubheading(); break;
            case MenuIds.RetryShortcuts: RegisterHotkeys(); break;
            case MenuIds.OpenFolder: OpenNotesFolder(); break;
            case MenuIds.ChooseFolder: ChooseNotesFolder(); break;
            case MenuIds.Semantic: ActivateSemanticMenu(); break;
            case MenuIds.RemoveModels: ConfirmRemoveModels(); break;
            case MenuIds.Setup: OpenSetup(manual: true); break;
            case MenuIds.Settings: OpenSettings(); break;
            case MenuIds.CheckUpdates:
            case MenuIds.RetryUpdate: CheckForUpdates(); break;
            case MenuIds.RestartToUpdate: RequestQuit(restartForUpdate: true); break;
            case MenuIds.DownloadInstaller: DownloadInstaller(); break;
            case MenuIds.Quit: RequestQuit(); break;
        }
    }

    /// Lets the tray menu release the foreground before the capture reads the frontmost window.
    private void AfterMenu(Action action)
    {
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(200) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            try { action(); }
            catch (Exception error) { log.Error($"Tray command failed ({error.GetType().Name}): {error}"); }
        };
        timer.Start();
    }

    private async Task CaptureSelectionFromMenuAsync(bool outsideSession = false)
    {
        try
        {
            await menuCapture.RunAsync(
                hadTarget => Coordinator.ShowToast(hadTarget
                    ? new(AppToastStyle.Warning, PlatformStrings.CouldNotCapture)
                    : new(AppToastStyle.Warning, PlatformStrings.NoTextSelected, Strings.NoTextSelectedSubtitle(BindingText(HotkeyAction.CaptureArea)))),
                context => Capture(CaptureTrigger.Selection, false, context, outsideSession));
        }
        catch (Exception error)
        {
            log.Error($"Tray Capture Selection failed ({error.GetType().Name}): {error}");
        }
    }

    private void OpenNotesFolder()
    {
        if (!FolderWritable && !Directory.Exists(pipeline.Vault.Root))
        {
            Coordinator.ShowToast(new(AppToastStyle.Warning, Strings.NotesFolderUnavailableTitle, Strings.OpenTraySetup));
            return;
        }

        try { ExplorerShell.Open(pipeline.Vault.Root); }
        catch (Exception error) { Coordinator.Report(error, Strings.CouldNotOpenFolder); }
    }

    internal void OpenUrl(string url)
    {
        try { Process.Start(new ProcessStartInfo { FileName = url, UseShellExecute = true }); }
        catch (Exception error) { log.Error($"Could not open a link: {error.GetType().Name}"); }
    }
}
