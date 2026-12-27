using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using CaptureApp.Overlay.Interop;

namespace CaptureApp.Overlay;

/// <summary>A non-TextBox control that takes the keyboard on click, so the first click activates the window.</summary>
public interface ITypingSurface { IInputElement FocusTarget { get; } }

public enum DismissReason { Explicit, ClickAway, DesktopSwitch, Handoff, OpenExternal, Quit, Expired, Replaced }

/// <summary>Result of an Escape cancel handler. Suppress keeps the window open, for when an inner overlay consumed the key.</summary>
public enum CancelResult { Close, Suppress }

/// <summary>UI-only window shell. Geometry always describes the visible surface, excluding shadow.</summary>
public class OverlayWindow : Window
{
    private static OverlayWindow? activePanel;
    private readonly bool interactive;
    private readonly bool receivesMouseClicks;
    private readonly FocusReturnTracker focus;
    private readonly DispatcherTimer desktopTimer;
    private HwndSource? source;
    private nint handle, returnTarget;
    private bool closing, handedOff;
    private Rect workArea;
    private readonly Grid frame;
    private readonly ScaleTransform scale = new(Tokens.One, Tokens.One);
    private readonly TranslateTransform travel = new();
    public bool IsSticky { get; set; }
    /// Stays open when another interactive panel presents.
    public bool KeepsOpenOnHandoff { get; set; }
    internal OverlayWindow? ReturnPanel { get; init; }
    public bool IsMovable { get; set; }
    public IPanelPositionStore? PositionStore { get; set; }
    public string PositionKey { get; set; } = PanelGeometry.SharedPositionKey;
    public Rect VisibleRect => PanelGeometry.VisibleRect(new Rect(Left, Top, Width, Height));
    public event Action<DismissReason>? Dismissed;
    public event Action? Resigned;
    public Func<bool>? ShouldDismiss { get; set; }
    public Func<CancelResult>? CancelHandler { get; set; }
    public OverlayWindow(OverlaySurface surface, bool interactive = true, FocusReturnTracker? focusTracker = null, bool receivesMouseClicks = false)
    {
        this.interactive = interactive;
        this.receivesMouseClicks = receivesMouseClicks;
        focus = focusTracker ?? FocusReturnTracker.Shared;
        AllowsTransparency = true;
        WindowStyle = WindowStyle.None;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        ShowActivated = false;
        Topmost = true;
        SetResourceReference(BackgroundProperty, "Transparent");
        frame = OverlaySurface.Frame(surface);
        frame.RenderTransformOrigin = new Point(Tokens.Center, Tokens.Center);
        var transforms = new TransformGroup(); transforms.Children.Add(scale); transforms.Children.Add(travel);
        frame.RenderTransform = transforms;
        Content = frame;
        var windowSize = PanelGeometry.WindowSize(new Size(surface.Width, surface.Height));
        Width = windowSize.Width;
        Height = windowSize.Height;
        desktopTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(Tokens.DesktopCheckMilliseconds) };
        desktopTimer.Tick += CheckDesktop;
        PreviewKeyDown += (_, e) => { if (e.Key == Key.Escape && CancelHandler?.Invoke() != CancelResult.Suppress) { Dismiss(); e.Handled = true; } };
    }
    protected override void OnSourceInitialized(EventArgs e)
    {
        base.OnSourceInitialized(e);
        handle = new WindowInteropHelper(this).Handle;
        source = HwndSource.FromHwnd(handle);
        source.AddHook(WindowProc);
        var styles = NativeMethods.GetWindowLongPtr(handle, NativeMethods.GwlExStyle) | NativeMethods.WsExToolWindow;
        if (!interactive)
        {
            styles |= NativeMethods.WsExNoActivate;
            if (!receivesMouseClicks) styles |= NativeMethods.WsExTransparent;
            else styles &= ~NativeMethods.WsExTransparent;
        }
        NativeMethods.SetWindowLongPtr(handle, NativeMethods.GwlExStyle, styles);
    }
    public void Present(bool typingNeeded = true, IInputElement? field = null)
    {
        if (closing) return;
        if (interactive)
        {
            returnTarget = activePanel is { closing: false } previous ? previous.returnTarget : focus.BeforeActivation();
            if (activePanel is { closing: false, KeepsOpenOnHandoff: false } old && old != this && old != ReturnPanel) { old.handedOff = true; old.Dismiss(DismissReason.Handoff, false); }
            if (ReturnPanel is { } parent) parent.IsHitTestVisible = false;
            activePanel = this;
        }
        var monitor = MonitorGeometry.UnderPointer(); workArea = monitor.WorkArea;
        var size = VisibleRect.Size;
        var stored = IsMovable ? PositionStore?.Load(PositionKey) : null;
        var visible = stored is { IsFinite: true } position ? PanelGeometry.FromPosition(position, size, workArea) : PanelGeometry.Default(size, workArea, interactive);
        var rect = PanelGeometry.WindowRect(visible);
        ApplyRect(rect);
        Opacity = SystemParameters.ClientAreaAnimation ? Tokens.Zero : Tokens.One;
        Show();
        // Place in physical pixels using the pointer monitor's DPI, including negative monitor origins.
        NativeMethods.SetWindowPos(handle, 0, (int)Math.Round(rect.X * monitor.Scale), (int)Math.Round(rect.Y * monitor.Scale), (int)Math.Round(rect.Width * monitor.Scale), (int)Math.Round(rect.Height * monitor.Scale), NativeMethods.SwpNoActivate | NativeMethods.SwpNoZOrder);
        if (interactive)
        {
            desktopTimer.Start();
            if (typingNeeded) ActivateForTyping(field);
        }
        Animate(true);
    }
    public void ActivateForTyping(IInputElement? field = null)
    {
        if (!interactive || closing) return;
        CaptureReturnTarget();
        Activate(); // Synchronous activation/focus before returning from a hotkey handler.
        if (field is not null) Keyboard.Focus(field);
    }
    /// Hands the foreground back to the window this panel took it from, leaving the panel open.
    public bool ReturnFocus()
    {
        if (closing || NativeMethods.GetForegroundWindow() != handle || !focus.CanRestore(returnTarget)) return false;
        focus.RestoreExplicit(returnTarget);
        return NativeMethods.GetForegroundWindow() == returnTarget;
    }
    private void CaptureReturnTarget() => returnTarget = focus.BeforeActivation();
    protected override void OnActivated(EventArgs e)
    {
        if (interactive && !closing) CaptureReturnTarget();
        base.OnActivated(e);
    }
    protected override void OnDeactivated(EventArgs e)
    {
        base.OnDeactivated(e);
        if (!interactive || closing || handedOff) return;
        Resigned?.Invoke();
        if (!IsSticky && activePanel?.ReturnPanel != this) Dismiss(DismissReason.ClickAway, false);
    }
    private void CheckDesktop(object? sender, EventArgs e)
    {
        if (!IsSticky && focus.DesktopAvailable && !focus.IsOnCurrentDesktop(handle)) Dismiss(DismissReason.DesktopSwitch, false);
    }
    public bool Dismiss(DismissReason reason = DismissReason.Explicit, bool animated = true)
    {
        if (closing) return true;
        if (ShouldDismiss?.Invoke() == false) return false;
        closing = true;
        desktopTimer.Stop();
        // Inactive first-click actions must leave the existing foreground untouched.
        var ownedForeground = NativeMethods.GetForegroundWindow() == handle;
        if (activePanel == this) activePanel = null;
        if (ReturnPanel is { closing: false } parent)
        {
            parent.IsHitTestVisible = true;
            if (reason == DismissReason.Explicit && ownedForeground)
            {
                activePanel = parent;
                parent.ActivateForTyping();
            }
            else if (!parent.IsActive && !parent.IsSticky) parent.Dismiss(DismissReason.ClickAway, false);
        }
        else if (reason == DismissReason.Explicit && ownedForeground) focus.RestoreExplicit(returnTarget);
        Dismissed?.Invoke(reason);
        if (animated && SystemParameters.ClientAreaAnimation) Animate(false);
        else Close();
        return true;
    }
    protected override void OnClosing(System.ComponentModel.CancelEventArgs e)
    {
        if (!closing) { e.Cancel = true; Dismiss(); return; }
        base.OnClosing(e);
    }
    protected override void OnClosed(EventArgs e)
    {
        desktopTimer.Stop(); source?.RemoveHook(WindowProc);
        base.OnClosed(e);
    }
    private nint WindowProc(nint hwnd, int message, nint wParam, nint lParam, ref bool handled)
    {
        if (message == NativeMethods.WmMouseActivate)
        {
            NativeMethods.GetCursorPos(out var pointer);
            var hit = InputHitTest(PointFromScreen(new Point(pointer.X, pointer.Y))) as DependencyObject;
            while (hit is not null && hit is not TextBoxBase && hit is not ITypingSurface) hit = VisualTreeHelper.GetParent(hit);
            if (hit is TextBoxBase text) { CaptureReturnTarget(); ActivateForTyping(text); }
            else if (hit is ITypingSurface surface) { CaptureReturnTarget(); ActivateForTyping(surface.FocusTarget); }
            else { handled = true; return NativeMethods.MaNoActivate; }
        }
        if (message == NativeMethods.WmDpiChanged)
        {
            var rect = Marshal.PtrToStructure<NativeMethods.Rect>(lParam);
            NativeMethods.SetWindowPos(hwnd, 0, rect.Left, rect.Top, rect.Right - rect.Left, rect.Bottom - rect.Top, NativeMethods.SwpNoActivate | NativeMethods.SwpNoZOrder);
            // WPF still processes this message to update the visual DPI.
        }
        return 0;
    }
    public void MoveFromBand()
    {
        if (!IsMovable || closing || Mouse.LeftButton != MouseButtonState.Pressed) return;
        DragMove();
        var monitor = MonitorGeometry.UnderPointer(); workArea = monitor.WorkArea;
        PositionStore?.Save(PositionKey, PanelGeometry.TopCenter(VisibleRect, workArea));
    }
    public void ResizeVisible(Size size, bool animated = true)
    {
        if (closing) return;
        var target = PanelGeometry.WindowRect(PanelGeometry.Resize(VisibleRect, size, workArea));
        if (!animated || !SystemParameters.ClientAreaAnimation) { ApplyRect(target); return; }
        foreach (var (property, value) in new[] { (LeftProperty, target.Left), (TopProperty, target.Top), (WidthProperty, target.Width), (HeightProperty, target.Height) })
        {
            var animation = Animation((double)GetValue(property), value, Tokens.ResizeDuration, true);
            animation.Completed += (_, _) => { SetValue(property, value); BeginAnimation(property, null); };
            BeginAnimation(property, animation);
        }
    }
    private void ApplyRect(Rect rect) { Left = rect.Left; Top = rect.Top; Width = rect.Width; Height = rect.Height; }
    private void Animate(bool appear)
    {
        if (!SystemParameters.ClientAreaAnimation) { Opacity = Tokens.One; if (!appear) Close(); return; }
        var duration = interactive ? (appear ? Tokens.PanelAppear : Tokens.PanelDisappear) : (appear ? Tokens.ToastAppear : Tokens.ToastDisappear);
        var opacity = Animation(appear ? Tokens.Zero : Opacity, appear ? Tokens.One : Tokens.Zero, duration, appear);
        if (!appear) opacity.Completed += (_, _) => Close();
        BeginAnimation(OpacityProperty, opacity);
        if (interactive && appear)
        {
            scale.BeginAnimation(ScaleTransform.ScaleXProperty, Animation(Tokens.PanelScale, Tokens.One, duration, true));
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, Animation(Tokens.PanelScale, Tokens.One, duration, true));
        }
        if (!interactive) travel.BeginAnimation(TranslateTransform.YProperty, Animation(appear ? Tokens.ToastTravel : Tokens.Zero, appear ? Tokens.Zero : Tokens.ToastTravel, duration, appear));
    }
    private static DoubleAnimation Animation(double from, double to, double seconds, bool easeOut) => new(from, to, TimeSpan.FromSeconds(seconds)) { EasingFunction = new CubicEase { EasingMode = easeOut ? EasingMode.EaseOut : EasingMode.EaseIn } };
}
