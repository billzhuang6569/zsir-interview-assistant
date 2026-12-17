using Microsoft.Win32;
using System.ComponentModel;
using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;

namespace ZSirCapture;

public partial class MainWindow : Window, IRecordingHost
{
    internal RecordingController Controller { get; }
    internal EdgeWindow Edge { get; }
    SettingsWindow? settings;
    readonly TrayMenu tray;
    HwndSource? source;
    bool animating, placed, dragging, clampPending, closed;
    internal IntPtr Handle => new WindowInteropHelper(this).Handle;
    bool IRecordingHost.IsEnabled => IsEnabled && settings == null;
    bool IRecordingHost.IsMinimized => WindowState == WindowState.Minimized;
    bool IRecordingHost.IsDocked => Edge?.IsDocked == true;
    internal MainWindow(string tools, bool automation = false, bool layoutOnly = false)
    {
        InitializeComponent();
        Controller = new RecordingController(tools, this, Dispatcher, automation, layoutOnly);
        DataContext = Controller.ViewModel;
        Edge = new EdgeWindow(this);
        tray = new TrayMenu(Controller, () => Reveal(true), Close);
        SourceInitialized += (_, _) =>
        {
            if (WindowEffects.Apply(this, mica: true)) { Root.Background = new SolidColorBrush(Color.FromArgb(217, 32, 34, 40)); }
            source = HwndSource.FromHwnd(Handle); source?.AddHook(WindowMessage);
            new WindowInteropHelper(Edge).EnsureHandle();
            Controller.ApplyCaptureVisibility();
        };
        Loaded += (_, _) => { if (!placed) { PlaceInitial(); placed = true; } UpdateDesktopCaption(); Controller.VisibilityChanged(); };
        DpiChanged += (_, _) => QueueClamp();
        SystemEvents.DisplaySettingsChanged += DisplaySettingsChanged;
        IsVisibleChanged += (_, _) => Controller.VisibilityChanged();
        StateChanged += (_, _) => Controller.VisibilityChanged();
        IsEnabledChanged += (_, _) => Controller.VisibilityChanged();
        PreviewMouseMove += (_, _) => Edge.ResetIdle();
        PreviewMouseDown += (_, _) => Edge.ResetIdle();
        PreviewMouseWheel += (_, _) => Edge.ResetIdle();
        PreviewKeyDown += (_, _) => Edge.ResetIdle();
        Closing += OnClosing;
        Closed += (_, _) => { closed = true; SystemEvents.DisplaySettingsChanged -= DisplaySettingsChanged; source?.RemoveHook(WindowMessage); tray.Dispose(); Edge.Close(); Controller.Dispose(); };
        Root.SizeChanged += AnimateHeight;
    }
    void PlaceInitial()
    {
        var area = ScreenGeometry.WorkingArea(Handle);
        Left = area.Right - ActualWidth - 16; Top = area.Top + 16;
    }
    void ClampToWorkingArea()
    {
        if (!IsLoaded || closed || Edge.IsDocked) return;
        if (dragging) { clampPending = true; return; }
        var position = ScreenGeometry.Clamp(Left, Top, ActualWidth, ActualHeight, ScreenGeometry.WorkingArea(Handle));
        Left = position.X; Top = position.Y;
    }
    void QueueClamp() => Dispatcher.BeginInvoke(DispatcherPriority.Loaded, new Action(ClampToWorkingArea));
    void DisplaySettingsChanged(object? sender, EventArgs e) => QueueClamp();
    void DragEmptyArea(object sender, MouseButtonEventArgs e)
    {
        for (DependencyObject? current = e.OriginalSource as DependencyObject; current != null && current != Root; current = current is Visual ? VisualTreeHelper.GetParent(current) : LogicalTreeHelper.GetParent(current))
            if (current is ButtonBase or ComboBox) return;
        if (e.ButtonState == MouseButtonState.Pressed)
        {
            dragging = true;
            try { DragMove(); }
            finally { dragging = false; if (clampPending) { clampPending = false; QueueClamp(); } }
        }
    }
    void AnimateHeight(object sender, SizeChangedEventArgs e)
    {
        if (!IsLoaded || Controller.Automation || !SystemParameters.ClientAreaAnimation || animating || !e.HeightChanged || e.PreviousSize.Height <= 0) return;
        animating = true;
        double oldHeight = e.PreviousSize.Height;
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, new Action(() =>
        {
            double target = Root.DesiredSize.Height;
            if (Math.Abs(target - oldHeight) < .5) { animating = false; return; }
            SizeToContent = SizeToContent.Manual; Height = target;
            var animation = new DoubleAnimation(oldHeight, target, TimeSpan.FromMilliseconds(150)) { EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } };
            animation.Completed += (_, _) => { BeginAnimation(HeightProperty, null); SizeToContent = SizeToContent.Height; animating = false; };
            BeginAnimation(HeightProperty, animation);
        }));
    }
    void CloseClick(object sender, RoutedEventArgs e) => Close();
    async void RecordClick(object sender, RoutedEventArgs e) { if (Controller.IsRecording) await Controller.StopRecordingAsync(); else if (!Controller.IsBusy) await Controller.StartRecordingAsync(); }
    async void ShareClick(object sender, RoutedEventArgs e)
    {
        if (!Controller.Sharing)
        {
            if (!Controller.CameraInstalled)
            {
                MessageBox.Show(this, "请先在解压目录中以管理员身份运行 Camera 文件夹内的 Install-Camera.cmd，重启飞书后再试。普通录制不需要安装。", "需要安装 ZSir Camera");
                return;
            }
            if (MessageBox.Show(this, "先在飞书中关闭实体摄像头。开启后，飞书请选择 ZSir Camera。其他本机应用也可读取此画面。停止录制后仍会共享，直到你结束共享或退出助手。", "开启 1080p 人像共享？",
                MessageBoxButton.OKCancel, MessageBoxImage.Information) != MessageBoxResult.OK) return;
        }
        await Controller.ToggleSharingAsync();
    }
    async void ReleaseCameraClick(object sender, RoutedEventArgs e) => await Controller.ReleaseCameraAsync();
    void ModeClick(object sender, RoutedEventArgs e) { Controller.SetMode((string)((RadioButton)sender).Tag); UpdateDesktopCaption(); }
    void TogglePreviewClick(object sender, RoutedEventArgs e) => Controller.TogglePreview();
    void FolderClick(object sender, RoutedEventArgs e) => Controller.OpenMaterialFolder();
    void RetryCamera(object sender, RoutedEventArgs e) => Controller.DetectDevices();
    void SettingsClick(object sender, RoutedEventArgs e)
    {
        if (!Controller.CanChangeStealth) return;
        var dialog = CreateSettingsWindow(); dialog.ShowDialog(); Controller.VisibilityChanged(); UpdateDesktopCaption();
    }
    internal SettingsWindow CreateSettingsWindow()
    {
        Controller.DetectDevices(); Controller.SetSettingsOpen(true);
        var dialog = new SettingsWindow(this, Controller); settings = dialog;
        dialog.SourceInitialized += (_, _) => Controller.ApplyCaptureVisibility();
        dialog.Closed += (_, _) => { settings = null; Controller.SetSettingsOpen(false); Controller.ApplyCaptureVisibility(); UpdateDesktopCaption(); };
        return dialog;
    }
    void UpdateDesktopCaption() => DesktopTile.Caption = Controller.Options.Mode == "meeting" ? (Controller.Options.SystemAudio ? "桌面 · 系统声音 · 独立话筒" : "桌面 · 独立话筒") : Controller.Options.SystemAudio ? "桌面 · 系统声音" : "桌面 · 无声音";
    bool IRecordingHost.ApplyCaptureVisibility(bool stealth)
    {
        bool result = Handle != IntPtr.Zero && CaptureVisibility.Apply(Handle, stealth);
        Edge.ApplyCaptureVisibility(); result &= Edge.Excluded;
        if (settings != null && settings.Handle != IntPtr.Zero) result &= CaptureVisibility.Apply(settings.Handle, stealth);
        return result;
    }
    bool IRecordingHost.ConfirmVisibleRecording() => MessageBox.Show(this, "已关闭「在录屏里隐身」：小窗会出现在本次桌面录制画面中（15 秒无操作后收起为边缘红点）。继续录制？", "录制提示", MessageBoxButton.OKCancel, MessageBoxImage.Warning) == MessageBoxResult.OK;
    void IRecordingHost.ShowError(Exception ex)
    {
        if (!IsLoaded)
        {
            RoutedEventHandler? show = null;
            show = (_, _) => { Loaded -= show; ((IRecordingHost)this).ShowError(ex); };
            Loaded += show; return;
        }
        if (ex.Message.Contains("Windows 隐私设置禁止"))
        {
            if (MessageBox.Show(this, ex.Message + "。打开 Windows 隐私设置？", "录制提示", MessageBoxButton.YesNo, MessageBoxImage.Warning) == MessageBoxResult.Yes)
                Process.Start(new ProcessStartInfo("ms-settings:privacy-" + (ex.Message.Contains("摄像头") ? "webcam" : "microphone")) { UseShellExecute = true });
        }
        else MessageBox.Show(this, ex.Message, "录制提示", MessageBoxButton.OK, MessageBoxImage.Warning);
    }
    void IRecordingHost.Notify(string message, string title) { if (!Controller.Automation) MessageBox.Show(settings ?? (Window)this, message, title); }
    public void Reveal(bool activate)
    {
        Edge?.Reveal(activate);
        if (!IsLoaded) return;
        Show(); if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        ClampToWorkingArea();
        if (activate) Activate();
    }
    void IRecordingHost.ResetIdle() => Edge.ResetIdle();
    void IRecordingHost.TickEdge() => Edge.Tick();
    bool closingAfterShare;
    async void OnClosing(object? sender, CancelEventArgs e)
    {
        if (closingAfterShare) return;
        if (Controller.IsBusy)
        {
            e.Cancel = true;
            if (!Controller.Automation) MessageBox.Show(this, "请先停止录制并等待保存完成，再关闭窗口。", "正在处理素材");
            return;
        }
        if (!Controller.Sharing) return;
        e.Cancel = true;
        if (MessageBox.Show(this, "退出会结束共享，使用 ZSir Camera 的飞书画面将中断。确定退出？", "仍在共享摄像头",
            MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) != MessageBoxResult.Yes) return;
        await Controller.CloseSharingAsync();
        closingAfterShare = true;
        _ = Dispatcher.BeginInvoke(new Action(Close));
    }
    IntPtr WindowMessage(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled) { Controller.HandleSystemMessage(message, wParam); return IntPtr.Zero; }
    internal IDisposable ScaleForLayoutTest(double factor) => SmokeTest.ScaleForLayoutTest(this, factor);
    internal void FitContent() => UpdateLayout();
}
