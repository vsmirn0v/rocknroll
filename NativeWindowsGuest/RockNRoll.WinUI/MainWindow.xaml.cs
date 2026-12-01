using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using RockNRoll.WinUI.Interop;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using Windows.ApplicationModel.DataTransfer;

namespace RockNRoll.WinUI;

public sealed partial class MainWindow : Window
{
    private const string DefaultTestJamUrl = "https://rock.glowsoft.ru/jams/test";

    private readonly CoreBridge _core = new();
    private readonly Stopwatch _launchStopwatch;
    private string? _activeSessionId;
    private string? _activeInvitationUrl;
    private FloatingPipWindow? _pipWindow;
    private IntPtr _primaryRenderer = IntPtr.Zero;
    private readonly DispatcherQueueTimer _toastTimer;
    private CancellationTokenSource? _notesDebounceCts;
    private CancellationTokenSource? _historySearchCts;
    private CancellationTokenSource? _mediaPumpCts;
    private CancellationTokenSource? _shareCaptureCts;
    private long _historySearchGeneration;
    private long _historySelectionGeneration;
    private bool _libraryReady;

    public MainWindow(Stopwatch? launchStopwatch = null)
    {
        _launchStopwatch = launchStopwatch ?? Stopwatch.StartNew();
        InitializeComponent();
        var workArea = Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(
            AppWindow.Id,
            Microsoft.UI.Windowing.DisplayAreaFallback.Primary).WorkArea;
        int targetW = Math.Clamp(1180, 640, Math.Max(640, workArea.Width - 20));
        int targetH = Math.Clamp(760, 480, Math.Max(480, workArea.Height - 20));
        AppWindow.Resize(new Windows.Graphics.SizeInt32(targetW, targetH));
        AppWindow.Move(new Windows.Graphics.PointInt32(workArea.X + 10, workArea.Y + 10));

        _toastTimer = DispatcherQueue.CreateTimer();
        _toastTimer.Interval = TimeSpan.FromSeconds(4);
        _toastTimer.IsRepeating = false;
        _toastTimer.Tick += (_, _) => StatusBanner.Text = _activeSessionId != null ? "In call" : "Ready (mic & camera start off)";

        StatusBanner.Text = "Ready (mic & camera start off)";
        Closed += OnWindowClosed;

        RecentRoomsList.ItemsSource = new[]
        {
            DefaultTestJamUrl,
            "https://telemost.yandex.ru/j/987654321"
        };

        // Defer engine warm-up, library open, and hardware/power COM checks off the UI thread (`872fd122` & `b96f6a17`).
        _ = Task.Run(InitializeBackgroundStartup);
        _ = Task.Run(InitializeHardwareDiagnosticsBackground);
    }

    private void InitializeBackgroundStartup()
    {
        bool webrtcEnabled = false;
        try
        {
            _core.WarmUpEngine();
            _core.InitializeLibrary();
            _libraryReady = true;
            webrtcEnabled = _core.IsLiveKitWebRtcEnabled;
            StartupTimingLog.Record("engine-and-library", _launchStopwatch.ElapsedMilliseconds);
        }
        catch (Exception ex)
        {
            DispatcherQueue.TryEnqueue(() => StatusBanner.Text = $"Library init error: {ex.Message}");
        }

        var history = _libraryReady ? _core.ListHistorySummaries(40) : Array.Empty<HistorySummaryDto>();
        StartupTimingLog.Record("history-loaded", _launchStopwatch.ElapsedMilliseconds);

        DispatcherQueue.TryEnqueue(() =>
        {
            WebRtcBadgeText.Text = webrtcEnabled ? "WebRTC M157 Linked" : "CoreRust Local Mode";
            PopulateHistory(history);
        });
    }

    private void InitializeHardwareDiagnosticsBackground()
    {
        string hwSummary = CollectHardwareDiagnostics();
        StartupTimingLog.Record("hardware-probe", _launchStopwatch.ElapsedMilliseconds);
        DispatcherQueue.TryEnqueue(() => DevicesDiagnosticsBox.Text = hwSummary);
    }

    private static string CollectHardwareDiagnostics()
    {
        try
        {
            string cap = CoreBridge.EnumerateWasapiEndpointsJson(1);
            string ren = CoreBridge.EnumerateWasapiEndpointsJson(0);
            string wgc = CoreBridge.ListCaptureSourcesJson();
            var pwr = CoreBridge.GetPowerStatus();
            int hid = CoreBridge.GetHidTelephonyDeviceCount();
            string pwrLine = pwr == null
                ? "Power: unknown"
                : $"Power: {(pwr.PluggedIn ? "AC Plugged" : "Battery")} | {pwr.BatteryPercent}% | Saver={pwr.PowerSaver}";
            return $"{pwrLine}\r\nHID Telephony Headsets: {hid}\r\n\r\nWASAPI Capture:\r\n{cap}\r\n\r\nWASAPI Render:\r\n{ren}\r\n\r\nWGC Sources:\r\n{wgc}";
        }
        catch (Exception ex)
        {
            return $"Native MediaBridge probe unavailable: {ex.Message}";
        }
    }

    public void HandleDeepLink(string url)
    {
        InvitationBox.Text = url;
        JoinInvitation(url, autoCopyInvite: false);
    }

    private void OnSidebarSectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (LivePanel == null || RecentPanel == null || HistoryPanel == null || DevicesPanel == null)
        {
            return;
        }
        int idx = SidebarSectionsList.SelectedIndex;
        LivePanel.Visibility = idx == 0 ? Visibility.Visible : Visibility.Collapsed;
        RecentPanel.Visibility = idx == 1 ? Visibility.Visible : Visibility.Collapsed;
        HistoryPanel.Visibility = idx == 2 ? Visibility.Visible : Visibility.Collapsed;
        DevicesPanel.Visibility = idx == 3 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnInstantMeetingClicked(object sender, RoutedEventArgs e)
    {
        // Two-click Instant Meeting flow (`d8caf4cd`): navigate to Live panel, copy invite, and join muted.
        SidebarSectionsList.SelectedIndex = 0;
        string target = string.IsNullOrWhiteSpace(InvitationBox.Text) ? DefaultTestJamUrl : InvitationBox.Text.Trim();
        InvitationBox.Text = target;
        JoinInvitation(target, autoCopyInvite: true);
    }

    private void OnJoinClicked(object sender, RoutedEventArgs e)
    {
        SidebarSectionsList.SelectedIndex = 0;
        string target = string.IsNullOrWhiteSpace(InvitationBox.Text) ? DefaultTestJamUrl : InvitationBox.Text.Trim();
        JoinInvitation(target, autoCopyInvite: false);
    }

    private void JoinInvitation(string rawUrl, bool autoCopyInvite)
    {
        // If a previous leave is draining or active, instant-leave cleanly before joining (`763b3ad4`).
        string? departingId = _activeSessionId != null
            ? PerformInstantLeave(dispatchNativeLeave: false)
            : null;

        string displayName = string.IsNullOrWhiteSpace(DisplayNameBox.Text) ? "Windows Guest" : DisplayNameBox.Text.Trim();
        JoinButton.IsEnabled = false;
        ShowToast("Connecting muted…");

        _ = Task.Run(() =>
        {
            if (departingId != null)
            {
                try
                {
                    _core.StartInstantLeave(departingId);
                }
                catch
                {
                    // Ignore if already cleared.
                }
            }

            string sessionId;
            string modeNote;
            try
            {
                var parsed = _core.ParseDestination(rawUrl, null);
                if (parsed.Engine == "Community" && _core.IsLiveKitWebRtcEnabled)
                {
                    try
                    {
                        sessionId = _core.JoinRockLive(parsed.InvitationUrl, displayName);
                        modeNote = "Connected live muted via WebRTC M157";
                    }
                    catch (Exception liveEx)
                    {
                        sessionId = _core.JoinMuted(parsed.InvitationUrl);
                        modeNote = $"Local muted session (live room unreachable: {liveEx.Message})";
                    }
                }
                else
                {
                    sessionId = _core.JoinMuted(parsed.InvitationUrl);
                    modeNote = $"Connected muted ({parsed.Engine})";
                }

                var ordered = _core.OrderParticipants([
                    new ParticipantInputDto("local", displayName, true, false, false, false)
                ]);

                DispatcherQueue.TryEnqueue(() =>
                {
                    _activeSessionId = sessionId;
                    _activeInvitationUrl = parsed.InvitationUrl;
                    JoinButton.IsEnabled = true;
                    MicToggle.IsEnabled = true;
                    MicToggle.IsChecked = false;
                    MicToggle.Content = "Mic: Off";
                    CameraToggle.IsEnabled = true;
                    CameraToggle.IsChecked = false;
                    CameraToggle.Content = "Cam: Off";
                    ShareToggle.IsEnabled = true;
                    ShareToggle.IsChecked = false;
                    ShareToggle.Content = "Share";
                    LeaveButton.IsEnabled = true;
                    ExportObsidianButton.IsEnabled = _libraryReady;

                    EnsurePrimaryRendererInitialized();
                    PresentInitialFrame(sessionId);
                    StartMediaPump(sessionId, displayName);

                    RosterStripText.Text = $"Participants ({ordered.Count}): {displayName} (muted)";

                    if (autoCopyInvite)
                    {
                        CopyTextToClipboard(parsed.InvitationUrl);
                        ShowToast($"{modeNote} — Invitation link copied");
                    }
                    else
                    {
                        ShowToast(modeNote);
                    }
                });
            }
            catch (Exception ex)
            {
                DispatcherQueue.TryEnqueue(() =>
                {
                    JoinButton.IsEnabled = true;
                    ShowToast($"Join failed: {ex.Message}");
                });
            }
        });
    }

    private void EnsurePrimaryRendererInitialized()
    {
        if (_primaryRenderer != IntPtr.Zero) return;
        try
        {
            IntPtr panelPtr = WinRT.MarshalInspectable<SwapChainPanel>.FromManaged(PrimaryVideoPanel);
            try
            {
                _primaryRenderer = CoreBridge.CreateRenderer(panelPtr);
            }
            finally
            {
                if (panelPtr != IntPtr.Zero) Marshal.Release(panelPtr);
            }
        }
        catch
        {
            // Safe when running without MediaBridge or D3D11 hardware.
        }
    }

    private void PresentInitialFrame(string sessionId)
    {
        IntPtr renderer = _primaryRenderer;
        if (renderer == IntPtr.Zero) return;
        _ = sessionId;
        _ = Task.Run(() =>
        {
            const uint w = 640;
            const uint h = 360;
            byte[] y = new byte[w * h];
            byte[] u = new byte[(w / 2) * (h / 2)];
            byte[] v = new byte[(w / 2) * (h / 2)];
            Array.Fill<byte>(y, 32);
            Array.Fill<byte>(u, 128);
            Array.Fill<byte>(v, 136);
            unsafe
            {
                fixed (byte* py = y)
                fixed (byte* pu = u)
                fixed (byte* pv = v)
                {
                    CoreBridge.PresentI420Frame(renderer, (IntPtr)py, (IntPtr)pu, (IntPtr)pv, (int)w, (int)(w / 2), (int)(w / 2), w, h);
                }
            }
        });
    }

    private void OnMicToggled(object sender, RoutedEventArgs e)
    {
        string? sessionId = _activeSessionId;
        if (sessionId == null) return;
        bool wantUnmute = MicToggle.IsChecked == true;
        MicToggle.Content = wantUnmute ? "Mic: Live" : "Mic: Off";
        _ = Task.Run(() =>
        {
            bool active = _core.SetMicrophone(sessionId, wantUnmute);
            DispatcherQueue.TryEnqueue(() =>
            {
                if (_activeSessionId != sessionId) return;
                MicToggle.IsChecked = active;
                MicToggle.Content = active ? "Mic: Live" : "Mic: Off";
                _pipWindow?.SetMutedState(!active);
            });
        });
    }

    private void OnCameraToggled(object sender, RoutedEventArgs e)
    {
        bool on = CameraToggle.IsChecked == true;
        CameraToggle.Content = on ? "Cam: Live" : "Cam: Off";
        ShowToast(on ? "Camera enabled" : "Camera stopped");
    }

    private void OnShareToggled(object sender, RoutedEventArgs e)
    {
        if (_activeSessionId == null)
        {
            ShareToggle.IsChecked = false;
            return;
        }
        bool on = ShareToggle.IsChecked == true;
        if (on)
        {
            ShareToggle.Content = "Sharing";
            StartScreenShareLoop(_activeSessionId);
        }
        else
        {
            StopScreenShareLoop(_activeSessionId);
            ShareToggle.Content = "Share";
            ShowToast("Screen capture stopped");
        }
    }

    private void StartMediaPump(string sessionId, string localDisplayName)
    {
        _mediaPumpCts?.Cancel();
        var cts = new CancellationTokenSource();
        _mediaPumpCts = cts;

        _ = Task.Run(async () =>
        {
            ulong lastSeq = 0;
            int ticks = 0;
            string lastRosterSummary = string.Empty;

            while (!cts.Token.IsCancellationRequested)
            {
                try
                {
                    var frame = _core.PollLatestVideoFrame(sessionId, lastSeq);
                    if (frame != null)
                    {
                        lastSeq = frame.Sequence;
                        IntPtr renderer = Volatile.Read(ref _primaryRenderer);
                        if (renderer != IntPtr.Zero)
                        {
                            unsafe
                            {
                                fixed (byte* py = frame.Y)
                                fixed (byte* pu = frame.U)
                                fixed (byte* pv = frame.V)
                                {
                                    CoreBridge.PresentI420Frame(
                                        renderer,
                                        (IntPtr)py,
                                        (IntPtr)pu,
                                        (IntPtr)pv,
                                        (int)frame.YStride,
                                        (int)frame.UStride,
                                        (int)frame.VStride,
                                        frame.Width,
                                        frame.Height);
                                }
                            }
                        }
                        _pipWindow?.PresentI420Frame(
                            frame.Y,
                            frame.U,
                            frame.V,
                            (int)frame.YStride,
                            (int)frame.UStride,
                            (int)frame.VStride,
                            frame.Width,
                            frame.Height);
                    }

                    if ((ticks % 30) == 0)
                    {
                        var remote = _core.ListLiveParticipants(sessionId);
                        var allInputs = new List<ParticipantInputDto>(1 + remote.Count)
                        {
                            new("local", localDisplayName, true, false, false, _shareCaptureCts != null)
                        };
                        foreach (var p in remote)
                        {
                            allInputs.Add(new ParticipantInputDto(p.Id, p.Name, false, p.Speaking, p.HasVideo, p.IsSharing));
                        }
                        var ordered = _core.OrderParticipants(allInputs);
                        var sharingIds = allInputs.Where(x => x.IsSharing).Select(x => x.Id).ToArray();
                        var plan = _core.ComputeVideoSubscriptions(ordered, 0, 9, sharingIds.FirstOrDefault(), null, sharingIds);
                        string summary = $"Participants ({ordered.Count}) · Video subs: {plan.SubscribedCameraIds.Count} cam / {plan.SubscribedShareIds.Count} share";
                        if (summary != lastRosterSummary)
                        {
                            lastRosterSummary = summary;
                            DispatcherQueue.TryEnqueue(() =>
                            {
                                if (_activeSessionId == sessionId)
                                {
                                    RosterStripText.Text = summary;
                                }
                            });
                        }
                    }

                    ticks++;
                    await Task.Delay(33, cts.Token);
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch
                {
                    await Task.Delay(120, cts.Token).ContinueWith(_ => { }, TaskContinuationOptions.None);
                }
            }
        }, cts.Token);
    }

    private void StartScreenShareLoop(string sessionId)
    {
        StopScreenShareLoop(null);
        var cts = new CancellationTokenSource();
        _shareCaptureCts = cts;

        _ = Task.Run(async () =>
        {
            IntPtr capture = IntPtr.Zero;
            bool shareStarted = false;
            try
            {
                IntPtr monitorHandle = FindPrimaryCaptureMonitorHandle();
                capture = CoreBridge.CreateScreenCapture(false, monitorHandle);
                if (capture == IntPtr.Zero)
                {
                    DispatcherQueue.TryEnqueue(() =>
                    {
                        ShareToggle.IsChecked = false;
                        ShareToggle.Content = "Share";
                        ShowToast("No monitor available for screen capture");
                    });
                    return;
                }

                const int maxW = 1920;
                const int maxH = 1080;
                byte[] yBuf = new byte[maxW * maxH];
                byte[] uBuf = new byte[(maxW / 2) * (maxH / 2)];
                byte[] vBuf = new byte[(maxW / 2) * (maxH / 2)];

                while (!cts.Token.IsCancellationRequested)
                {
                    if (CoreBridge.CaptureScreenFrameI420(capture, yBuf, uBuf, vBuf, out uint w, out uint h) && w >= 2 && h >= 2)
                    {
                        int yLen = (int)(w * h);
                        int uvLen = (int)((w / 2) * (h / 2));
                        byte[] yFrame = yBuf.AsSpan(0, yLen).ToArray();
                        byte[] uFrame = uBuf.AsSpan(0, uvLen).ToArray();
                        byte[] vFrame = vBuf.AsSpan(0, uvLen).ToArray();

                        if (!shareStarted)
                        {
                            _core.StartScreenShare(sessionId, w, h);
                            shareStarted = true;
                            DispatcherQueue.TryEnqueue(() => ShowToast($"Sharing primary display ({w}x{h})"));
                        }
                        _core.PushScreenShareI420(sessionId, yFrame, uFrame, vFrame, w, w / 2, w / 2, w, h);
                    }
                    await Task.Delay(100, cts.Token);
                }
            }
            catch (OperationCanceledException)
            {
                // Stopped normally.
            }
            catch (Exception ex)
            {
                DispatcherQueue.TryEnqueue(() =>
                {
                    ShareToggle.IsChecked = false;
                    ShareToggle.Content = "Share";
                    ShowToast($"Screen share error: {ex.Message}");
                });
            }
            finally
            {
                if (capture != IntPtr.Zero)
                {
                    CoreBridge.DestroyScreenCapture(capture);
                }
                if (shareStarted)
                {
                    try { _core.StopScreenShare(sessionId); } catch { }
                }
            }
        }, cts.Token);
    }

    private void StopScreenShareLoop(string? sessionId)
    {
        var cts = Interlocked.Exchange(ref _shareCaptureCts, null);
        cts?.Cancel();
        cts?.Dispose();
        if (sessionId != null)
        {
            _ = Task.Run(() =>
            {
                try { _core.StopScreenShare(sessionId); } catch { }
            });
        }
    }

    private static IntPtr FindPrimaryCaptureMonitorHandle()
    {
        try
        {
            string json = CoreBridge.ListCaptureSourcesJson();
            using var doc = JsonDocument.Parse(json);
            foreach (var elem in doc.RootElement.EnumerateArray())
            {
                if (elem.TryGetProperty("kind", out var kindProp) &&
                    kindProp.GetString() == "monitor" &&
                    elem.TryGetProperty("id", out var idProp))
                {
                    string? hex = idProp.GetString();
                    if (!string.IsNullOrEmpty(hex) &&
                        hex.StartsWith("0x", StringComparison.OrdinalIgnoreCase) &&
                        long.TryParse(hex.AsSpan(2), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out long val))
                    {
                        return new IntPtr(val);
                    }
                }
            }
        }
        catch
        {
            // Ignore parse errors and return Zero.
        }
        return IntPtr.Zero;
    }

    private void OnCopyInviteClicked(object sender, RoutedEventArgs e)
    {
        string url = _activeInvitationUrl ?? (string.IsNullOrWhiteSpace(InvitationBox.Text) ? DefaultTestJamUrl : InvitationBox.Text.Trim());
        CopyTextToClipboard(url);
        ShowToast("Invitation link copied");
    }

    private static void CopyTextToClipboard(string text)
    {
        try
        {
            var pkg = new DataPackage();
            pkg.SetText(text);
            Clipboard.SetContent(pkg);
        }
        catch
        {
            // Clipboard may be locked transiently by another process.
        }
    }

    private void OnLeaveClicked(object sender, RoutedEventArgs e)
    {
        PerformInstantLeave();
    }

    private string? PerformInstantLeave(bool dispatchNativeLeave = true)
    {
        string? departingId = _activeSessionId;
        _activeSessionId = null;
        _activeInvitationUrl = null;

        _mediaPumpCts?.Cancel();
        _mediaPumpCts = null;
        StopScreenShareLoop(null);

        // Instant Leave (`763b3ad4`): update UI & hide PiP synchronously before draining network.
        MicToggle.IsEnabled = false;
        MicToggle.IsChecked = false;
        MicToggle.Content = "Mic: Off";
        CameraToggle.IsEnabled = false;
        CameraToggle.IsChecked = false;
        CameraToggle.Content = "Cam: Off";
        ShareToggle.IsEnabled = false;
        ShareToggle.IsChecked = false;
        ShareToggle.Content = "Share";
        LeaveButton.IsEnabled = false;
        ExportObsidianButton.IsEnabled = false;
        RosterStripText.Text = "Participants: not connected";

        _pipWindow?.Close();
        _pipWindow = null;

        IntPtr renderer = Interlocked.Exchange(ref _primaryRenderer, IntPtr.Zero);
        if (renderer != IntPtr.Zero)
        {
            CoreBridge.DestroyRendererAsync(renderer);
        }

        if (dispatchNativeLeave && departingId != null)
        {
            string targetId = departingId;
            _ = Task.Run(() =>
            {
                try
                {
                    _core.StartInstantLeave(targetId);
                }
                catch
                {
                    // Ignore if already cleared.
                }
            });
        }
        ShowToast("Left meeting instantly");
        return departingId;
    }

    private void OnNotesChanged(object sender, TextChangedEventArgs e)
    {
        if (!_libraryReady || _activeSessionId == null) return;
        string sid = _activeSessionId;
        string markdown = NotesEditorBox.Text;

        _notesDebounceCts?.Cancel();
        var cts = new CancellationTokenSource();
        _notesDebounceCts = cts;

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(350, cts.Token);
                long rev = _core.SaveNote(sid, markdown);
                DispatcherQueue.TryEnqueue(() => ShowToast($"Saved on device (rev {rev})"));
            }
            catch (OperationCanceledException)
            {
                // Coalesced by newer edit.
            }
            catch (Exception ex)
            {
                DispatcherQueue.TryEnqueue(() => ShowToast($"Save failed: {ex.Message}"));
            }
        });
    }

    private void OnExportObsidianClicked(object sender, RoutedEventArgs e)
    {
        if (!_libraryReady || _activeSessionId == null) return;
        string sid = _activeSessionId;
        string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "RockNRoll");
        string vaultDir = Path.Combine(root, "ObsidianVault");
        string backupDir = Path.Combine(root, "MeetingLibrary", "ExportBackups");

        _ = Task.Run(() =>
        {
            try
            {
                string path = _core.ExportObsidianNote(sid, vaultDir, backupDir);
                DispatcherQueue.TryEnqueue(() => ShowToast($"Exported to Obsidian: {Path.GetFileName(path)}"));
            }
            catch (Exception ex)
            {
                DispatcherQueue.TryEnqueue(() => ShowToast($"Obsidian export failed: {ex.Message}"));
            }
        });
    }

    private void OnRecentRoomClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is string url)
        {
            InvitationBox.Text = url;
            SidebarSectionsList.SelectedIndex = 0;
            JoinInvitation(url, autoCopyInvite: false);
        }
    }

    private void OnHistorySearchChanged(object sender, TextChangedEventArgs e)
    {
        if (!_libraryReady) return;
        string query = HistorySearchBox.Text.Trim();
        var prevCts = _historySearchCts;
        var cts = new CancellationTokenSource();
        _historySearchCts = cts;
        prevCts?.Cancel();
        prevCts?.Dispose();
        CancellationToken token = cts.Token;
        long gen = Interlocked.Increment(ref _historySearchGeneration);

        _ = Task.Run(async () =>
        {
            try
            {
                if (string.IsNullOrEmpty(query))
                {
                    var summaries = _core.ListHistorySummaries(40);
                    DispatcherQueue.TryEnqueue(() =>
                    {
                        if (Interlocked.Read(ref _historySearchGeneration) != gen) return;
                        PopulateHistory(summaries);
                    });
                }
                else
                {
                    await Task.Delay(150, token);
                    var hits = _core.Search(query, 30);
                    DispatcherQueue.TryEnqueue(() =>
                    {
                        if (Interlocked.Read(ref _historySearchGeneration) != gen) return;
                        HistoryListView.ItemsSource = hits.Select(h => $"{h.Title} — {h.Snippet}").ToArray();
                    });
                }
            }
            catch (OperationCanceledException)
            {
                // Coalesced by newer search input.
            }
        });
    }

    private void OnRefreshHistoryClicked(object sender, RoutedEventArgs e)
    {
        if (!_libraryReady) return;
        _ = Task.Run(() =>
        {
            var summaries = _core.ListHistorySummaries(40);
            DispatcherQueue.TryEnqueue(() => PopulateHistory(summaries));
        });
    }

    private void PopulateHistory(IReadOnlyList<HistorySummaryDto> summaries)
    {
        HistoryListView.ItemsSource = summaries;
    }

    private void OnHistoryItemClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is HistorySummaryDto summary)
        {
            long gen = Interlocked.Increment(ref _historySelectionGeneration);
            HistoryPreviewText.Text = $"{summary.Title} (rev {summary.NoteRevision}):\r\n{summary.NotePreview}";
            if (!_libraryReady) return;
            string sessionId = summary.SessionId;
            string fallbackPreview = summary.NotePreview;
            string title = summary.Title;
            long revision = summary.NoteRevision;
            _ = Task.Run(() =>
            {
                string? full = _core.GetNote(sessionId);
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (Interlocked.Read(ref _historySelectionGeneration) != gen) return;
                    HistoryPreviewText.Text = $"{title} (rev {revision}):\r\n{full ?? fallbackPreview}";
                });
            });
        }
    }

    private void OnRefreshDevicesClicked(object sender, RoutedEventArgs e)
    {
        _ = Task.Run(() =>
        {
            string summary = CollectHardwareDiagnostics();
            DispatcherQueue.TryEnqueue(() => DevicesDiagnosticsBox.Text = summary);
        });
    }

    private void OnRunSyncClicked(object sender, RoutedEventArgs e)
    {
        bool activeCall = _activeSessionId != null;
        string syncDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "RockNRoll",
            "SyncReplica");
        SyncStatusText.Text = "Running E2EE sync…";

        _ = Task.Run(() =>
        {
            try
            {
                var outcome = _core.RunFolderSyncOnce(syncDir, "windows-device-sync", activeCall, 5000);
                DispatcherQueue.TryEnqueue(() =>
                {
                    SyncStatusText.Text = outcome.Status == "deferred_during_call"
                        ? "Sync deferred cleanly while call is active"
                        : $"Sync {outcome.Status} (uploaded={outcome.Uploaded}, downloaded={outcome.Downloaded})";
                });
            }
            catch (Exception ex)
            {
                DispatcherQueue.TryEnqueue(() => SyncStatusText.Text = $"Sync error: {ex.Message}");
            }
        });
    }

    private void OnTogglePipClicked(object sender, RoutedEventArgs e)
    {
        if (_pipWindow == null)
        {
            _pipWindow = new FloatingPipWindow();
            _pipWindow.SetMutedState(MicToggle.IsChecked != true);
            _pipWindow.ToggleMuteRequested += wantUnmute =>
            {
                string? sid = _activeSessionId;
                if (sid == null) return;
                _ = Task.Run(() =>
                {
                    bool active = _core.SetMicrophone(sid, wantUnmute);
                    DispatcherQueue.TryEnqueue(() =>
                    {
                        if (_activeSessionId != sid) return;
                        MicToggle.IsChecked = active;
                        MicToggle.Content = active ? "Mic: Live" : "Mic: Off";
                        _pipWindow?.SetMutedState(!active);
                    });
                });
            };
            _pipWindow.ReturnToMeetingRequested += () =>
            {
                AppWindow.Show();
                Activate();
            };
            _pipWindow.Closed += (_, _) => _pipWindow = null;
            _pipWindow.Activate();
        }
        else
        {
            _pipWindow.Close();
            _pipWindow = null;
        }
    }

    private void ShowToast(string message)
    {
        StatusBanner.Text = message;
        _toastTimer.Stop();
        _toastTimer.Start();
    }

    private void OnWindowClosed(object sender, WindowEventArgs args)
    {
        if (_activeSessionId != null)
        {
            // Closing the meeting window hides it while keeping call audio active; only Leave terminates.
            args.Handled = true;
            IntPtr renderer = Interlocked.Exchange(ref _primaryRenderer, IntPtr.Zero);
            if (renderer != IntPtr.Zero)
            {
                CoreBridge.DestroyRendererAsync(renderer);
            }
            AppWindow.Hide();
        }
        else
        {
            _historySearchCts?.Cancel();
            _mediaPumpCts?.Cancel();
            StopScreenShareLoop(null);
            IntPtr renderer = Interlocked.Exchange(ref _primaryRenderer, IntPtr.Zero);
            if (renderer != IntPtr.Zero)
            {
                CoreBridge.DestroyRendererAsync(renderer);
            }
            _core.Dispose();
        }
    }
}
