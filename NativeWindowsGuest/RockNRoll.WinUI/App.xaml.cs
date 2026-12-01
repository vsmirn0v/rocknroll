using Microsoft.UI.Xaml;
using Microsoft.Win32;
using Microsoft.Windows.AppNotifications;
using RockNRoll.WinUI.Interop;
using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using Velopack;

namespace RockNRoll.WinUI;

public partial class App : Application
{
    private const string SingleInstanceMutexName = "Local\\RockNRollNativeGuestSingleInstance";
    private const string DeepLinkPipeName = "RockNRollNativeGuestDeepLink";
    private Mutex? _instanceMutex;
    private MainWindow? _mainWindow;
    private StartupHitchWatchdog? _launchHitchWatchdog;

    [STAThread]
    public static void Main(string[] args)
    {
        VelopackApp.Build().Run();
        WinRT.ComWrappersSupport.InitializeComWrappers();
        Start(p =>
        {
            var context = new Microsoft.UI.Dispatching.DispatcherQueueSynchronizationContext(
                Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread());
            SynchronizationContext.SetSynchronizationContext(context);
            _ = new App();
        });
    }

    public App()
    {
        InitializeComponent();
        UnhandledException += (_, e) =>
        {
            try
            {
                string logDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "RockNRoll");
                Directory.CreateDirectory(logDir);
                File.AppendAllText(Path.Combine(logDir, "startup.log"), $"{DateTimeOffset.Now:O} Unhandled: {e.Exception}\r\n");
            }
            catch
            {
            }
        };
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var launchStopwatch = Stopwatch.StartNew();
        _instanceMutex = new Mutex(true, SingleInstanceMutexName, out bool isPrimary);
        var cliArgs = Environment.GetCommandLineArgs();
        string? deepLink = cliArgs.FirstOrDefault(a => a.StartsWith("conferenceguest://", StringComparison.OrdinalIgnoreCase));

        if (!isPrimary)
        {
            if (!string.IsNullOrWhiteSpace(deepLink))
            {
                ForwardDeepLinkToPrimary(deepLink);
            }
            Exit();
            return;
        }

        // Snappy startup (872fd122): activate MainWindow on frame 1 before touching
        // HKCU protocol registry keys or AppNotificationManager COM registration.
        _mainWindow = new MainWindow(launchStopwatch);
        _mainWindow.Closed += (_, eventArgs) =>
        {
            if (!eventArgs.Handled)
            {
                _launchHitchWatchdog?.Dispose();
                _launchHitchWatchdog = null;
            }
        };
        _mainWindow.Activate();
        StartupTimingLog.Record("window-activated", launchStopwatch.ElapsedMilliseconds);
        _launchHitchWatchdog = new StartupHitchWatchdog(
            action => _mainWindow.DispatcherQueue.TryEnqueue(() => action()),
            launchStopwatch);
        StartDeepLinkListener();

        _ = Task.Run(RegisterProtocolHandler);
        _mainWindow.DispatcherQueue.TryEnqueue(() =>
        {
            StartupTimingLog.Record("startup-first-turn", launchStopwatch.ElapsedMilliseconds);
            try
            {
                AppNotificationManager.Default.Register();
            }
            catch
            {
                // Non-fatal in unpackaged environments without COM notification activator registration.
            }
        });

        if (!string.IsNullOrWhiteSpace(deepLink))
        {
            _mainWindow.HandleDeepLink(deepLink);
        }
    }

    private static void RegisterProtocolHandler()
    {
        try
        {
            string exePath = Environment.ProcessPath ?? string.Empty;
            if (string.IsNullOrEmpty(exePath)) return;
            using var root = Registry.CurrentUser.CreateSubKey(@"Software\Classes\conferenceguest");
            root.SetValue(string.Empty, "URL:Rock'n'Roll Invitation");
            root.SetValue("URL Protocol", string.Empty);
            using var cmd = root.CreateSubKey(@"shell\open\command");
            cmd.SetValue(string.Empty, $"\"{exePath}\" \"%1\"");
        }
        catch
        {
            // Non-fatal if policy blocks HKCU class writes.
        }
    }

    private static void ForwardDeepLinkToPrimary(string url)
    {
        try
        {
            using var client = new NamedPipeClientStream(".", DeepLinkPipeName, PipeDirection.Out);
            client.Connect(1500);
            byte[] payload = Encoding.UTF8.GetBytes(url);
            client.Write(payload, 0, payload.Length);
            client.Flush();
        }
        catch
        {
            // Primary instance may be shutting down.
        }
    }

    private void StartDeepLinkListener()
    {
        _ = Task.Run(async () =>
        {
            while (true)
            {
                try
                {
                    using var server = new NamedPipeServerStream(DeepLinkPipeName, PipeDirection.In);
                    await server.WaitForConnectionAsync();
                    using var ms = new MemoryStream();
                    await server.CopyToAsync(ms);
                    string link = Encoding.UTF8.GetString(ms.ToArray()).Trim();
                    if (!string.IsNullOrEmpty(link) && _mainWindow != null)
                    {
                        _mainWindow.DispatcherQueue.TryEnqueue(() => _mainWindow.HandleDeepLink(link));
                    }
                }
                catch
                {
                    await Task.Delay(250);
                }
            }
        });
    }
}
