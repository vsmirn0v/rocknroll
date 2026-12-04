using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;
using uniffi.rocknroll_core;

namespace RockNRoll.WinUI.Interop;

public sealed record HistorySummaryDto(
    string SessionId,
    string Title,
    string? Invitation,
    long StartedAt,
    long? EndedAt,
    string State,
    string NotePreview,
    long NoteRevision)
{
    public override string ToString() =>
        string.IsNullOrEmpty(NotePreview) ? Title : $"{Title} — {NotePreview}";
}

public sealed record ParticipantInputDto(
    string Id,
    string Name,
    bool IsLocal,
    bool Speaking,
    bool HasVideo,
    bool IsSharing);

public sealed record ViewportPlanDto(
    IReadOnlyList<string> SubscribedCameraIds,
    IReadOnlyList<string> SubscribedShareIds);

public sealed record SyncOutcomeDto(
    string Status,
    uint Uploaded,
    uint Downloaded);

public sealed record PowerSnapshotDto(
    bool PluggedIn,
    int BatteryPercent,
    bool PowerSaver);

public sealed record VideoFrameDto(
    ulong Sequence,
    string ParticipantId,
    bool IsScreenShare,
    uint Width,
    uint Height,
    uint YStride,
    uint UStride,
    uint VStride,
    byte[] Y,
    byte[] U,
    byte[] V);

public sealed record LiveParticipantDto(
    string Id,
    string Name,
    bool Speaking,
    bool HasVideo,
    bool IsSharing);

public sealed record ChatMessageDto(
    string Id,
    string SenderId,
    string SenderName,
    string Text,
    long TimestampMs)
{
    public override string ToString() => $"{SenderName}: {Text}";
}

public sealed record ReactionEventDto(
    string SenderId,
    string SenderName,
    string Reaction,
    long TimestampMs);

public sealed record AudioDeviceDto(
    string Id,
    string Name,
    bool IsDefault,
    bool IsBluetoothHfp)
{
    public override string ToString() => IsDefault ? $"{Name} (Default)" : Name;
}

public sealed record CameraDeviceDto(
    string Id,
    string Name)
{
    public override string ToString() => Name;
}

public static class StartupTimingLog
{
    private static readonly object LogLock = new();

    public static string FormatEvent(string phase, long elapsedMs)
    {
        return JsonSerializer.Serialize(new
        {
            @event = "startup-timing",
            phase,
            ms = elapsedMs
        });
    }

    public static string FormatHitchEvent(long blockedMs, long sinceLaunchMs, bool pending)
    {
        return JsonSerializer.Serialize(new
        {
            @event = "main-thread-hitch",
            blockedMs,
            sinceLaunchMs,
            pending
        });
    }

    public static void Record(string phase, long elapsedMs, string? logPath = null)
    {
        AppendLine(FormatEvent(phase, elapsedMs), logPath);
    }

    public static void RecordHitch(long blockedMs, long sinceLaunchMs, bool pending, string? logPath = null)
    {
        AppendLine(FormatHitchEvent(blockedMs, sinceLaunchMs, pending), logPath);
    }

    private static void AppendLine(string payload, string? logPath)
    {
        try
        {
            string targetPath = logPath ?? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "RockNRoll",
                "startup.log");
            string? dir = Path.GetDirectoryName(targetPath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }
            string line = $"{DateTimeOffset.Now:O} {payload}{Environment.NewLine}";
            lock (LogLock)
            {
                File.AppendAllText(targetPath, line);
            }
        }
        catch
        {
            // Non-fatal if diagnostics directory is read-only.
        }
    }
}

/// <summary>
/// Watches the UI dispatcher for post-launch stalls exceeding a threshold (250 ms by default)
/// over an initial startup window (30 s by default) and logs main-thread-hitch telemetry.
/// </summary>
public sealed class StartupHitchWatchdog : IDisposable
{
    private readonly Func<Action, bool> _enqueueOnUiThread;
    private readonly Stopwatch _launchStopwatch;
    private readonly double _deadlineMs;
    private readonly double _hitchThresholdMs;
    private readonly Action<long, long, bool> _onHitch;
    private readonly object _lock = new();
    private Timer? _timer;
    private double? _inFlightStartedMs;
    private bool _reportedCurrentHitch;
    private bool _disposed;

    public StartupHitchWatchdog(
        Func<Action, bool> enqueueOnUiThread,
        Stopwatch launchStopwatch,
        TimeSpan? duration = null,
        TimeSpan? pollInterval = null,
        TimeSpan? hitchThreshold = null,
        Action<long, long, bool>? onHitch = null)
    {
        _enqueueOnUiThread = enqueueOnUiThread;
        _launchStopwatch = launchStopwatch;
        double durationMs = (duration ?? TimeSpan.FromSeconds(30)).TotalMilliseconds;
        _deadlineMs = _launchStopwatch.Elapsed.TotalMilliseconds + durationMs;
        TimeSpan interval = pollInterval ?? TimeSpan.FromMilliseconds(250);
        _hitchThresholdMs = (hitchThreshold ?? TimeSpan.FromMilliseconds(250)).TotalMilliseconds;
        _onHitch = onHitch ?? ((blockedMs, sinceLaunchMs, pending) =>
            StartupTimingLog.RecordHitch(blockedMs, sinceLaunchMs, pending));

        _timer = new Timer(_ => Tick(), null, interval, interval);
    }

    private void Tick()
    {
        double nowMs = _launchStopwatch.Elapsed.TotalMilliseconds;
        if (nowMs >= _deadlineMs)
        {
            Dispose();
            return;
        }

        long? activeDurationMs = null;
        bool shouldPing = false;
        lock (_lock)
        {
            if (_disposed) return;
            if (_inFlightStartedMs.HasValue)
            {
                double elapsedMs = nowMs - _inFlightStartedMs.Value;
                if (elapsedMs >= _hitchThresholdMs && !_reportedCurrentHitch)
                {
                    _reportedCurrentHitch = true;
                    activeDurationMs = (long)Math.Round(elapsedMs);
                }
            }
            else
            {
                _inFlightStartedMs = nowMs;
                _reportedCurrentHitch = false;
                shouldPing = true;
            }
        }

        if (activeDurationMs.HasValue)
        {
            _onHitch(activeDurationMs.Value, (long)Math.Round(nowMs), true);
        }

        if (!shouldPing) return;

        bool queued = false;
        try
        {
            queued = _enqueueOnUiThread(CompletePing);
        }
        catch
        {
            queued = false;
        }

        if (!queued)
        {
            lock (_lock)
            {
                _inFlightStartedMs = null;
                _reportedCurrentHitch = false;
            }
        }
    }

    private void CompletePing()
    {
        double completedMs = _launchStopwatch.Elapsed.TotalMilliseconds;
        long? finishedBlockedMs = null;
        lock (_lock)
        {
            if (_inFlightStartedMs.HasValue)
            {
                double elapsedMs = completedMs - _inFlightStartedMs.Value;
                if (elapsedMs >= _hitchThresholdMs)
                {
                    finishedBlockedMs = (long)Math.Round(elapsedMs);
                }
            }
            _inFlightStartedMs = null;
            _reportedCurrentHitch = false;
        }

        if (finishedBlockedMs.HasValue)
        {
            _onHitch(finishedBlockedMs.Value, (long)Math.Round(completedMs), false);
        }
    }

    public void Dispose()
    {
        Timer? active;
        lock (_lock)
        {
            if (_disposed) return;
            _disposed = true;
            active = _timer;
            _timer = null;
            _inFlightStartedMs = null;
            _reportedCurrentHitch = false;
        }
        active?.Dispose();
    }
}

/// <summary>
/// Real interop facade bridging WinUI 3 (and cross-platform .NET tests)
/// to UniFFI-generated RockNRollCore (`rocknroll_core`) and native Windows `RockNRoll.MediaBridge.dll`.
/// </summary>
public sealed class CoreBridge : IDisposable
{
    private readonly Lazy<MeetingEngineHandle> _engine = new(
        () => new MeetingEngineHandle(),
        LazyThreadSafetyMode.ExecutionAndPublication);
    private LibraryHandle? _library;
    private string _dbPath = string.Empty;

    private MeetingEngineHandle Engine => _engine.Value;

    public bool IsEngineInitialized => _engine.IsValueCreated;

    public void WarmUpEngine()
    {
        _ = _engine.Value;
    }

    public void InitializeLibrary(string? overrideDataDir = null)
    {
        string localRoot = overrideDataDir
            ?? Environment.GetEnvironmentVariable("ROCKNROLL_DATA_DIR")
            ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "RockNRoll");
        _dbPath = Path.Combine(localRoot, "MeetingLibrary", "library.sqlite3");
        Directory.CreateDirectory(Path.GetDirectoryName(_dbPath)!);
        _library?.Dispose();
        _library = LibraryHandle.Open(_dbPath);
    }

    public string DatabasePath => _dbPath;

    public bool IsLiveKitWebRtcEnabled => RocknrollCoreMethods.IsLivekitWebrtcEnabled();

    public string JoinRockLive(string rawUrl, string displayName)
    {
        var dest = RocknrollCoreMethods.ParseJoinDestination(rawUrl, null);
        string sessionId = Engine.JoinRockLive(dest.InvitationUrl, displayName);
        _library?.CreateOrUpdateSession(
            sessionId,
            dest.RoomId,
            dest.InvitationUrl,
            TimeZoneInfo.Local.Id,
            "active"
        );
        return sessionId;
    }

    public IReadOnlyList<string> ExtractCalendarLinks(
        string? url,
        string? location,
        string? notes,
        string? title)
    {
        return RocknrollCoreMethods.ExtractCalendarLinks(url, location, notes, title).ToArray();
    }

    public (string Engine, string InvitationUrl, string RoomId, uint MaxNameScalars)? DetectMeetingDestination(string rawUrl)
    {
        var detected = Engine.DetectMeetingDestination(rawUrl);
        return detected == null
            ? null
            : (detected.Engine.ToString(), detected.InvitationUrl, detected.RoomId, detected.DisplayNameMaxScalars);
    }

    public (string Engine, string InvitationUrl, string RoomId, uint MaxNameScalars)? ResolveCalendarEventInvitation(
        string? url,
        string? location,
        string? notes,
        string? title)
    {
        var resolved = Engine.ResolveCalendarEventInvitation(url, location, notes, title);
        return resolved == null
            ? null
            : (resolved.Engine.ToString(), resolved.InvitationUrl, resolved.RoomId, resolved.DisplayNameMaxScalars);
    }

    public (string Engine, string InvitationUrl, string RoomId, uint MaxNameScalars)? DetectJitsiDestination(string rawUrl)
    {
        var detected = Engine.DetectJitsiDestination(rawUrl);
        return detected == null
            ? null
            : (detected.Engine.ToString(), detected.InvitationUrl, detected.RoomId, detected.DisplayNameMaxScalars);
    }

    public string JoinJitsiLive(string rawUrl, string displayName, string? roomId = null)
    {
        string sessionId = Engine.JoinJitsiLive(rawUrl, displayName);
        string resolvedRoomId = !string.IsNullOrWhiteSpace(roomId)
            ? roomId
            : Uri.TryCreate(rawUrl, UriKind.Absolute, out var uri)
                ? (uri.AbsolutePath.Trim('/').Split('/', StringSplitOptions.RemoveEmptyEntries).LastOrDefault() ?? "jitsi-room")
                : "jitsi-room";
        _library?.CreateOrUpdateSession(
            sessionId,
            resolvedRoomId,
            rawUrl,
            TimeZoneInfo.Local.Id,
            "active"
        );
        return sessionId;
    }

    public string JoinMuted(string rawUrl)
    {
        var dest = RocknrollCoreMethods.ParseJoinDestination(rawUrl, null);
        string sessionId = Engine.JoinFresh(dest.InvitationUrl);
        _library?.CreateOrUpdateSession(
            sessionId,
            dest.RoomId,
            dest.InvitationUrl,
            TimeZoneInfo.Local.Id,
            "active"
        );
        return sessionId;
    }

    public bool SetMicrophone(string sessionId, bool enabled)
    {
        return Engine.SetMicrophone(sessionId, enabled);
    }

    public bool Reconnect(string sessionId, bool automatic)
    {
        return Engine.Reconnect(sessionId, automatic);
    }

    public void StartInstantLeave(string sessionId)
    {
        Engine.StartInstantLeave(sessionId);
    }

    public IReadOnlyList<string> VisibleSessionIds()
    {
        return Engine.VisibleSessionIds();
    }

    public IReadOnlyList<string> OrderParticipants(IReadOnlyList<ParticipantInputDto> participants)
    {
        var input = participants
            .Select(p => new FfiParticipantInput(p.Id, p.Name, p.IsLocal, p.Speaking, p.HasVideo, p.IsSharing))
            .ToArray();
        return Engine.OrderParticipants(input);
    }

    public ViewportPlanDto ComputeVideoSubscriptions(
        IReadOnlyList<string> orderedIds,
        uint pageStart,
        uint pageSize,
        string? focusedShareId,
        string? focusedCameraId,
        IReadOnlyList<string> sharingIds)
    {
        var plan = Engine.ComputeVideoSubscriptions(
            orderedIds.ToArray(),
            pageStart,
            pageSize,
            focusedShareId,
            focusedCameraId,
            sharingIds.ToArray());
        return new ViewportPlanDto(plan.SubscribedCameraIds, plan.SubscribedShareIds);
    }

    public long SaveNote(string sessionId, string markdown)
    {
        if (_library == null) throw new InvalidOperationException("Library not initialized.");
        return _library.SaveNote(sessionId, markdown);
    }

    public string? GetNote(string sessionId)
    {
        if (_library == null) throw new InvalidOperationException("Library not initialized.");
        return _library.GetNote(sessionId);
    }

    public IReadOnlyList<HistorySummaryDto> ListHistorySummaries(uint limit = 50)
    {
        if (_library == null) throw new InvalidOperationException("Library not initialized.");
        return _library.ListHistorySummaries(limit)
            .Select(h => new HistorySummaryDto(
                h.SessionId,
                h.Title,
                h.Invitation,
                h.StartedAt,
                h.EndedAt,
                h.State,
                h.NotePreview,
                h.NoteRevision))
            .ToArray();
    }

    public string ExportObsidianNote(string sessionId, string vaultDir, string backupDir)
    {
        if (_library == null) throw new InvalidOperationException("Library not initialized.");
        return _library.ExportObsidianNote(sessionId, vaultDir, backupDir);
    }

    public IReadOnlyList<(string Id, string SessionId, string Title, string Snippet)> Search(string query, uint limit = 20)
    {
        if (_library == null) throw new InvalidOperationException("Library not initialized.");
        return _library.Search(query, limit)
            .Select(h => (h.Id, h.SessionId, h.Title, h.Snippet))
            .ToArray();
    }

    public SyncOutcomeDto RunFolderSyncOnce(string rootDir, string passphrase, bool activeCall, uint timeoutMs = 5000)
    {
        var outcome = RocknrollCoreMethods.RunFolderSyncOnce(rootDir, passphrase, activeCall, timeoutMs);
        return new SyncOutcomeDto(outcome.Status, outcome.Uploaded, outcome.Downloaded);
    }

    public (string Engine, string InvitationUrl, string RoomId, uint MaxNameScalars) ParseDestination(
        string rawUrl,
        string? joinLinkHost = null)
    {
        var d = RocknrollCoreMethods.ParseJoinDestination(rawUrl, joinLinkHost);
        return (d.Engine.ToString(), d.InvitationUrl, d.RoomId, d.DisplayNameMaxScalars);
    }

    public string DecodeGuestPassword(string encodedPsw)
    {
        return RocknrollCoreMethods.DecodeGuestPassword(encodedPsw);
    }

    public (string Markdown, bool HadConflict, string? ArchivedLoser) MergeNoteThreeWay(
        string? baseMarkdown,
        string localMarkdown,
        ulong localLamport,
        string localDeviceId,
        string remoteMarkdown,
        ulong remoteLamport,
        string remoteDeviceId)
    {
        var res = RocknrollCoreMethods.MergeNoteThreeWay(
            baseMarkdown,
            localMarkdown,
            localLamport,
            localDeviceId,
            remoteMarkdown,
            remoteLamport,
            remoteDeviceId
        );
        return (res.Markdown, res.HadConflict, res.ArchivedLoser);
    }

    public void Leave(string sessionId)
    {
        Engine.Leave(sessionId);
    }

    public VideoFrameDto? PollLatestVideoFrame(string sessionId, ulong afterSequence)
    {
        var f = Engine.PollLatestVideoFrame(sessionId, afterSequence);
        return f == null
            ? null
            : new VideoFrameDto(
                f.Sequence,
                f.ParticipantId,
                f.IsScreenShare,
                f.Width,
                f.Height,
                f.YStride,
                f.UStride,
                f.VStride,
                f.Y,
                f.U,
                f.V);
    }

    public IReadOnlyList<LiveParticipantDto> ListLiveParticipants(string sessionId)
    {
        return Engine.ListLiveParticipants(sessionId)
            .Select(p => new LiveParticipantDto(p.Id, p.Name, p.Speaking, p.HasVideo, p.IsSharing))
            .ToArray();
    }

    public void StartScreenShare(string sessionId, uint width, uint height)
    {
        Engine.StartScreenShare(sessionId, width, height);
    }

    public void PushScreenShareI420(
        string sessionId,
        byte[] y,
        byte[] u,
        byte[] v,
        uint yStride,
        uint uStride,
        uint vStride,
        uint width,
        uint height)
    {
        Engine.PushScreenShareI420(sessionId, y, u, v, yStride, uStride, vStride, width, height);
    }

    public void StopScreenShare(string sessionId)
    {
        Engine.StopScreenShare(sessionId);
    }

    public void StartCamera(string sessionId, uint width, uint height)
    {
        Engine.StartCamera(sessionId, width, height);
    }

    public void PushCameraI420(
        string sessionId,
        byte[] y,
        byte[] u,
        byte[] v,
        uint yStride,
        uint uStride,
        uint vStride,
        uint width,
        uint height)
    {
        Engine.PushCameraI420(sessionId, y, u, v, yStride, uStride, vStride, width, height);
    }

    public void StopCamera(string sessionId)
    {
        Engine.StopCamera(sessionId);
    }

    public IReadOnlyList<VideoFrameDto> PollParticipantVideoFrames(
        string sessionId,
        ulong afterSequence,
        IReadOnlyList<string> subscribedIds)
    {
        return Engine.PollParticipantVideoFrames(sessionId, afterSequence, subscribedIds.ToArray())
            .Select(f => new VideoFrameDto(
                f.Sequence,
                f.ParticipantId,
                f.IsScreenShare,
                f.Width,
                f.Height,
                f.YStride,
                f.UStride,
                f.VStride,
                f.Y,
                f.U,
                f.V))
            .ToArray();
    }

    public ChatMessageDto SendChatMessage(string sessionId, string senderName, string text)
    {
        var m = Engine.SendChatMessage(sessionId, senderName, text);
        return new ChatMessageDto(m.Id, m.SenderId, m.SenderName, m.Text, m.TimestampMs);
    }

    public IReadOnlyList<ChatMessageDto> DrainChatMessages(string sessionId)
    {
        return Engine.DrainChatMessages(sessionId)
            .Select(m => new ChatMessageDto(m.Id, m.SenderId, m.SenderName, m.Text, m.TimestampMs))
            .ToArray();
    }

    public bool SendReaction(string sessionId, string senderName, string reaction, double? nowSec = null)
    {
        double t = nowSec ?? (DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0);
        return Engine.SendReaction(sessionId, senderName, reaction, t);
    }

    public IReadOnlyList<ReactionEventDto> DrainReactions(string sessionId)
    {
        return Engine.DrainReactions(sessionId)
            .Select(r => new ReactionEventDto(r.SenderId, r.SenderName, r.Reaction, r.TimestampMs))
            .ToArray();
    }

    // Native Windows MediaBridge helpers
    public static int MediaBridgeVersion() => MediaBridgeNative.rnr_media_bridge_version();

    public static IntPtr CreateRenderer(IntPtr swapChainPanelNative) =>
        MediaBridgeNative.rnr_renderer_create(swapChainPanelNative);

    public static bool PresentI420Frame(
        IntPtr renderer,
        IntPtr y,
        IntPtr u,
        IntPtr v,
        int yStride,
        int uStride,
        int vStride,
        uint width,
        uint height) =>
        MediaBridgeNative.rnr_renderer_present_i420(renderer, y, u, v, yStride, uStride, vStride, width, height) != 0;

    public static bool ResizeRenderer(IntPtr renderer, uint width, uint height) =>
        renderer != IntPtr.Zero && MediaBridgeNative.rnr_renderer_resize(renderer, width, height) != 0;

    public static bool ClearRenderer(IntPtr renderer) =>
        renderer != IntPtr.Zero && MediaBridgeNative.rnr_renderer_clear(renderer) != 0;

    public static void DestroyRendererAsync(IntPtr renderer)
    {
        if (renderer != IntPtr.Zero)
        {
            MediaBridgeNative.rnr_renderer_destroy_async(renderer);
        }
    }

    public static string EnumerateWasapiEndpointsJson(int flow)
    {
        char[] buf = new char[8192];
        int len = MediaBridgeNative.rnr_wasapi_enumerate_json(flow, buf, buf.Length);
        return len > 0 ? new string(buf, 0, len) : "[]";
    }

    public static PowerSnapshotDto? GetPowerStatus()
    {
        int ok = MediaBridgeNative.rnr_power_status(out int plugged, out int battery, out int saver);
        return ok != 0 ? new PowerSnapshotDto(plugged != 0, battery, saver != 0) : null;
    }

    public static string ListCaptureSourcesJson()
    {
        char[] buf = new char[16384];
        int len = MediaBridgeNative.rnr_wgc_list_sources_json(buf, buf.Length);
        return len > 0 ? new string(buf, 0, len) : "[]";
    }

    public static bool ExcludeWindowFromCapture(IntPtr hwnd) =>
        MediaBridgeNative.rnr_exclude_window_from_capture(hwnd) != 0;

    public static int GetHidTelephonyDeviceCount() =>
        MediaBridgeNative.rnr_hid_telephony_device_count();

    public static IntPtr CreateScreenCapture(bool isWindow, IntPtr targetHandle) =>
        MediaBridgeNative.rnr_wgc_capture_create(isWindow ? 1 : 0, targetHandle);

    public static unsafe bool CaptureScreenFrameI420(
        IntPtr captureHandle,
        byte[] yBuf,
        byte[] uBuf,
        byte[] vBuf,
        out uint width,
        out uint height)
    {
        width = 0;
        height = 0;
        if (captureHandle == IntPtr.Zero) return false;
        fixed (byte* py = yBuf)
        fixed (byte* pu = uBuf)
        fixed (byte* pv = vBuf)
        {
            return MediaBridgeNative.rnr_wgc_capture_frame_i420(
                captureHandle,
                (IntPtr)py,
                yBuf.Length,
                (IntPtr)pu,
                uBuf.Length,
                (IntPtr)pv,
                vBuf.Length,
                out width,
                out height) != 0;
        }
    }

    public static void DestroyScreenCapture(IntPtr captureHandle)
    {
        if (captureHandle != IntPtr.Zero)
        {
            MediaBridgeNative.rnr_wgc_capture_destroy(captureHandle);
        }
    }

    public static string ListCameraDevicesJson()
    {
        char[] buf = new char[8192];
        int len = MediaBridgeNative.rnr_camera_list_devices_json(buf, buf.Length);
        return len > 0 ? new string(buf, 0, len) : "[]";
    }

    public static IntPtr CreateCameraCapture(string? symbolicLink) =>
        MediaBridgeNative.rnr_camera_capture_create(string.IsNullOrEmpty(symbolicLink) ? null : symbolicLink);

    public static unsafe bool CaptureCameraFrameI420(
        IntPtr captureHandle,
        byte[] yBuf,
        byte[] uBuf,
        byte[] vBuf,
        out uint width,
        out uint height)
    {
        width = 0;
        height = 0;
        if (captureHandle == IntPtr.Zero) return false;
        fixed (byte* py = yBuf)
        fixed (byte* pu = uBuf)
        fixed (byte* pv = vBuf)
        {
            return MediaBridgeNative.rnr_camera_capture_frame_i420(
                captureHandle,
                (IntPtr)py,
                yBuf.Length,
                (IntPtr)pu,
                uBuf.Length,
                (IntPtr)pv,
                vBuf.Length,
                out width,
                out height) != 0;
        }
    }

    public static void DestroyCameraCapture(IntPtr captureHandle)
    {
        if (captureHandle != IntPtr.Zero)
        {
            MediaBridgeNative.rnr_camera_capture_destroy(captureHandle);
        }
    }

    public static bool SetHidMuteLed(bool muted) =>
        MediaBridgeNative.rnr_hid_telephony_set_mute_led(muted ? 1 : 0) != 0;

    public static string GetDefaultWasapiEndpointId(int flow)
    {
        char[] buf = new char[512];
        int len = MediaBridgeNative.rnr_wasapi_get_default_endpoint_id(flow, buf, buf.Length);
        return len > 0 ? new string(buf, 0, len) : string.Empty;
    }

    public void Dispose()
    {
        _library?.Dispose();
        if (_engine.IsValueCreated)
        {
            _engine.Value.Dispose();
        }
    }

    internal static class MediaBridgeNative
    {
        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_media_bridge_version();

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern IntPtr rnr_renderer_create(IntPtr swapChainPanelNative);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_renderer_present_i420(
            IntPtr handle,
            IntPtr y,
            IntPtr u,
            IntPtr v,
            int yStride,
            int uStride,
            int vStride,
            uint width,
            uint height);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_renderer_resize(IntPtr handle, uint width, uint height);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_renderer_clear(IntPtr handle);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern void rnr_renderer_destroy_async(IntPtr handle);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Unicode)]
        internal static extern int rnr_wasapi_enumerate_json(int flow, [Out] char[] outBuf, int outBufChars);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_power_status(out int outPluggedIn, out int outBatteryPercent, out int outPowerSaver);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Unicode)]
        internal static extern int rnr_wgc_list_sources_json([Out] char[] outBuf, int outBufChars);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_exclude_window_from_capture(IntPtr hwnd);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_hid_telephony_device_count();

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern IntPtr rnr_wgc_capture_create(int isWindow, IntPtr targetHandle);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_wgc_capture_frame_i420(
            IntPtr handle,
            IntPtr yOut,
            int yCap,
            IntPtr uOut,
            int uCap,
            IntPtr vOut,
            int vCap,
            out uint outWidth,
            out uint outHeight);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern void rnr_wgc_capture_destroy(IntPtr handle);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Unicode)]
        internal static extern int rnr_camera_list_devices_json([Out] char[] outBuf, int outBufChars);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Unicode)]
        internal static extern IntPtr rnr_camera_capture_create(string? symbolicLinkOrNull);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_camera_capture_frame_i420(
            IntPtr handle,
            IntPtr yOut,
            int yCap,
            IntPtr uOut,
            int uCap,
            IntPtr vOut,
            int vCap,
            out uint outWidth,
            out uint outHeight);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern void rnr_camera_capture_destroy(IntPtr handle);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall)]
        internal static extern int rnr_hid_telephony_set_mute_led(int muted);

        [DllImport("RockNRoll.MediaBridge.dll", CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Unicode)]
        internal static extern int rnr_wasapi_get_default_endpoint_id(int flow, [Out] char[] outBuf, int outBufChars);
    }
}
