using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using RockNRoll.WinUI.Interop;
using System.Runtime.InteropServices;
using Windows.Graphics;
using WinRT.Interop;

namespace RockNRoll.WinUI;

public sealed partial class FloatingPipWindow : Window
{
    private IntPtr _rendererHandle = IntPtr.Zero;

    public event Action<bool>? ToggleMuteRequested;
    public event Action? ReturnToMeetingRequested;

    public FloatingPipWindow()
    {
        InitializeComponent();
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.IsAlwaysOnTop = true;
            presenter.IsResizable = true;
            presenter.SetBorderAndTitleBar(true, false);
        }
        AppWindow.Resize(new SizeInt32(420, 260));

        // Exclude the floating PiP window from screen sharing (Stage 4 parity).
        try
        {
            IntPtr hwnd = WindowNative.GetWindowHandle(this);
            CoreBridge.ExcludeWindowFromCapture(hwnd);

            IntPtr panelPtr = WinRT.MarshalInspectable<SwapChainPanel>.FromManaged(PipVideoPanel);
            try
            {
                _rendererHandle = CoreBridge.CreateRenderer(panelPtr);
            }
            finally
            {
                if (panelPtr != IntPtr.Zero) Marshal.Release(panelPtr);
            }
        }
        catch
        {
            // Safe when native MediaBridge DLL is absent in design preview.
        }

        Closed += (_, _) =>
        {
            IntPtr handle = Interlocked.Exchange(ref _rendererHandle, IntPtr.Zero);
            if (handle != IntPtr.Zero)
            {
                CoreBridge.DestroyRendererAsync(handle);
            }
        };
    }

    public void SetMutedState(bool muted)
    {
        PipMicToggle.IsChecked = !muted;
        PipMicToggle.Content = muted ? "Mic: Off" : "Mic: Live";
    }

    public bool PresentI420Frame(byte[] y, byte[] u, byte[] v, int yStride, int uStride, int vStride, uint width, uint height)
    {
        IntPtr handle = Volatile.Read(ref _rendererHandle);
        if (handle == IntPtr.Zero) return false;
        unsafe
        {
            fixed (byte* py = y)
            fixed (byte* pu = u)
            fixed (byte* pv = v)
            {
                return CoreBridge.PresentI420Frame(handle, (IntPtr)py, (IntPtr)pu, (IntPtr)pv, yStride, uStride, vStride, width, height);
            }
        }
    }

    private void OnPipMicToggled(object sender, RoutedEventArgs e)
    {
        ToggleMuteRequested?.Invoke(PipMicToggle.IsChecked == true);
    }

    private void OnReturnClicked(object sender, RoutedEventArgs e)
    {
        ReturnToMeetingRequested?.Invoke();
    }
}
