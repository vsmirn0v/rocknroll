using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using RockNRoll.WinUI.Interop;
using uniffi.rocknroll_core;
using Xunit;

namespace RockNRoll.Core.Tests;

public sealed class CoreInteropTests
{
    [Fact]
    public void ParsesDestinationsAndDecodesGuestPasswordThroughRustFfi()
    {
        using var bridge = new CoreBridge();
        var rock = bridge.ParseDestination("conferenceguest://join?url=https%3A%2F%2Frock.glowsoft.ru%2Fjams%2Ftest");
        Assert.Equal("Community", rock.Engine);
        Assert.Equal("test", rock.RoomId);
        Assert.Equal(60u, rock.MaxNameScalars);

        var tm = bridge.ParseDestination("https://telemost.360.yandex.ru/j/987654321");
        Assert.Equal("Telemost", tm.Engine);
        Assert.Equal("987654321", tm.RoomId);

        byte[] mask = Encoding.UTF8.GetBytes("sberdevices-prefix");
        byte[] pw = Encoding.UTF8.GetBytes("win99");
        byte[] raw = new byte[1 + pw.Length];
        raw[0] = (byte)('0' + pw.Length);
        for (int i = 0; i < pw.Length; i++) raw[i + 1] = (byte)(pw[i] ^ mask[i]);
        string unpadded = Convert.ToBase64String(raw).TrimEnd('=');

        Assert.Equal("win99", bridge.DecodeGuestPassword(unpadded));

        bool webrtcEnabled = bridge.IsLiveKitWebRtcEnabled;
        if (Environment.GetEnvironmentVariable("ROCKNROLL_EXPECT_LIVEKIT_WEBRTC") == "1")
        {
            Assert.True(webrtcEnabled);
        }
    }

    [Fact]
    public void ExposesJitsiEngineVariantAndValidationOverUniFfi()
    {
        Assert.Contains("Jitsi", Enum.GetNames<FfiEngineKind>());
        using var bridge = new CoreBridge();
        Assert.Throws<CoreFfiException.InvalidInput>(() => bridge.JoinJitsiLive("not a valid url", "Win"));

        var links = bridge.ExtractCalendarLinks(
            null,
            "Join https://jitsi.speechpro.com/DK5.",
            "Deck: https://cdn.example.org/slides.pdf\nRoom: https://kachat.app/jitsi/test",
            "Planning"
        );
        Assert.Equal(
            ["https://jitsi.speechpro.com/DK5", "https://kachat.app/jitsi/test"],
            links
        );

        var resolvedTelemost = bridge.ResolveCalendarEventInvitation(
            null,
            "https://telemost.yandex.ru/j/12345678901234",
            "Notes only",
            "Sync"
        );
        Assert.NotNull(resolvedTelemost);
        Assert.Equal("Telemost", resolvedTelemost!.Value.Engine);
    }

    [Fact]
    public void CaptureGateRejectsStaleUnmuteOverUniFfi()
    {
        using var gate = new CaptureGateHandle(true);
        Assert.True(gate.IsMuted());
        ulong staleToken = gate.State();
        gate.SetMuted(true);
        Assert.False(gate.UnmuteIfState(staleToken));
        Assert.True(gate.IsMuted());

        ulong freshToken = gate.State();
        Assert.True(gate.UnmuteIfState(freshToken));
        Assert.False(gate.IsMuted());
    }

    [Fact]
    public void LibraryAndMeetingEngineLifecycleAndSnappyApisWorkEndToEnd()
    {
        string tmp = Path.Combine(Path.GetTempPath(), $"rnr-cs-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tmp);
        try
        {
            using var bridge = new CoreBridge();
            bridge.InitializeLibrary(tmp);

            string sid = bridge.JoinMuted("https://rock.glowsoft.ru/jams/test");
            Assert.Contains(sid, bridge.VisibleSessionIds());
            Assert.True(bridge.SetMicrophone(sid, true));
            Assert.True(bridge.Reconnect(sid, automatic: true));
            Assert.False(bridge.Reconnect(sid, automatic: false));

            long rev1 = bridge.SaveNote(sid, "Репетиция Windows сборки");
            long rev2 = bridge.SaveNote(sid, "Репетиция Windows сборки + DirectML");
            Assert.Equal(1, rev1);
            Assert.Equal(2, rev2);
            Assert.Equal("Репетиция Windows сборки + DirectML", bridge.GetNote(sid));

            var summaries = bridge.ListHistorySummaries(20);
            Assert.Single(summaries);
            Assert.Equal(2, summaries[0].NoteRevision);
            Assert.Contains("DirectML", summaries[0].NotePreview);

            var hits = bridge.Search("СБОРКИ");
            Assert.Single(hits);
            Assert.Equal(sid, hits[0].SessionId);

            string vaultDir = Path.Combine(tmp, "Vault");
            string backupDir = Path.Combine(tmp, "Backups");
            string exportedPath = bridge.ExportObsidianNote(sid, vaultDir, backupDir);
            Assert.True(File.Exists(exportedPath));

            var merged = bridge.MergeNoteThreeWay("A\nB", "A\nLocal", 1, "mac", "A\nRemote", 2, "win");
            Assert.True(merged.HadConflict);
            Assert.Contains("Remote", merged.Markdown);
            Assert.Contains("> Note from another device:", merged.Markdown);

            // Roster ordering stability across speaker updates + viewport video subscription demand
            var ordered1 = bridge.OrderParticipants([
                new ParticipantInputDto("p2", "Boris", false, false, true, false),
                new ParticipantInputDto("local", "Vlad", true, false, false, false),
                new ParticipantInputDto("p1", "Alice", false, true, true, true),
            ]);
            Assert.Equal(["local", "p1", "p2"], ordered1);
            var subPlan = bridge.ComputeVideoSubscriptions(ordered1, 0, 2, "p1", null, ["p1"]);
            Assert.Equal(["local", "p1"], subPlan.SubscribedCameraIds);
            Assert.Equal(["p1"], subPlan.SubscribedShareIds);

            // Sync defers immediately during calls and completes cleanly when idle
            string syncDir = Path.Combine(tmp, "Sync");
            var deferred = bridge.RunFolderSyncOnce(syncDir, "pw", activeCall: true, timeoutMs: 5000);
            Assert.Equal("deferred_during_call", deferred.Status);
            var completed = bridge.RunFolderSyncOnce(syncDir, "pw", activeCall: false, timeoutMs: 5000);
            Assert.Equal("completed", completed.Status);

            // Screen share & camera video frame loopback + chat & reaction round-trip over UniFFI
            bridge.StartScreenShare(sid, 4, 4);
            bridge.PushScreenShareI420(sid, new byte[16], new byte[4], new byte[4], 4, 2, 2, 4, 4);
            var polled = bridge.PollLatestVideoFrame(sid, 0);
            Assert.NotNull(polled);
            Assert.True(polled!.IsScreenShare);
            Assert.Equal(4u, polled.Width);
            Assert.Null(bridge.PollLatestVideoFrame(sid, polled.Sequence));
            bridge.StopScreenShare(sid);

            bridge.StartCamera(sid, 4, 4);
            bridge.PushCameraI420(sid, new byte[16], new byte[4], new byte[4], 4, 2, 2, 4, 4);
            var tileFrames = bridge.PollParticipantVideoFrames(sid, 0, ["local"]);
            Assert.Single(tileFrames);
            Assert.False(tileFrames[0].IsScreenShare);
            bridge.StopCamera(sid);

            Assert.ThrowsAny<Exception>(() => bridge.SendChatMessage(sid, "Win", new string('x', 2001)));
            var sentChat = bridge.SendChatMessage(sid, "Win", "Hello WinUI");
            Assert.Equal("Hello WinUI", sentChat.Text);
            var drainedChat = bridge.DrainChatMessages(sid);
            Assert.Single(drainedChat);
            Assert.Empty(bridge.DrainChatMessages(sid));

            Assert.True(bridge.SendReaction(sid, "Win", "👍", nowSec: 20.0));
            Assert.False(bridge.SendReaction(sid, "Win", "🔥", nowSec: 20.1));
            Assert.True(bridge.SendReaction(sid, "Win", "🔥", nowSec: 20.5));
            Assert.Equal(2, bridge.DrainReactions(sid).Count);

            // Instant leave immediately hides session from visible UI
            bridge.StartInstantLeave(sid);
            Assert.DoesNotContain(sid, bridge.VisibleSessionIds());
        }
        finally
        {
            if (Directory.Exists(tmp)) Directory.Delete(tmp, recursive: true);
        }
    }

    [Fact]
    public void WindowsMediaBridgeNativeExportsWorkOnWindows()
    {
        if (!OperatingSystem.IsWindows())
        {
            return;
        }

        Assert.Equal(4, CoreBridge.MediaBridgeVersion());

        string camJson = CoreBridge.ListCameraDevicesJson();
        using var camDoc = JsonDocument.Parse(camJson);
        Assert.Equal(JsonValueKind.Array, camDoc.RootElement.ValueKind);

        string defRender = CoreBridge.GetDefaultWasapiEndpointId(0);
        Assert.NotNull(defRender);
        _ = CoreBridge.SetHidMuteLed(true);

        string capJson = CoreBridge.ListCaptureSourcesJson();
        using var capDoc = JsonDocument.Parse(capJson);
        Assert.Equal(JsonValueKind.Array, capDoc.RootElement.ValueKind);

        string? monitorHex = null;
        foreach (var item in capDoc.RootElement.EnumerateArray())
        {
            if (item.TryGetProperty("kind", out var k) && k.GetString() == "monitor" &&
                item.TryGetProperty("id", out var idProp))
            {
                monitorHex = idProp.GetString();
                break;
            }
        }
        if (!string.IsNullOrEmpty(monitorHex) && monitorHex.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
        {
            long monVal = Convert.ToInt64(monitorHex[2..], 16);
            IntPtr capHandle = CoreBridge.CreateScreenCapture(false, new IntPtr(monVal));
            if (capHandle != IntPtr.Zero)
            {
                try
                {
                    byte[] yCap = new byte[1920 * 1080];
                    byte[] uCap = new byte[960 * 540];
                    byte[] vCap = new byte[960 * 540];
                    bool got = CoreBridge.CaptureScreenFrameI420(capHandle, yCap, uCap, vCap, out uint capW, out uint capH);
                    Assert.True(got);
                    Assert.True(capW >= 2 && capH >= 2);
                }
                finally
                {
                    CoreBridge.DestroyScreenCapture(capHandle);
                }
            }
        }

        string wasapiJson = CoreBridge.EnumerateWasapiEndpointsJson(1);
        using var wasapiDoc = JsonDocument.Parse(wasapiJson);
        Assert.Equal(JsonValueKind.Array, wasapiDoc.RootElement.ValueKind);

        var power = CoreBridge.GetPowerStatus();
        Assert.NotNull(power);

        int hidCount = CoreBridge.GetHidTelephonyDeviceCount();
        Assert.True(hidCount >= 0);

        IntPtr renderer = CoreBridge.CreateRenderer(IntPtr.Zero);
        Assert.NotEqual(IntPtr.Zero, renderer);
        try
        {
            byte[] y = new byte[16 * 16];
            byte[] u = new byte[8 * 8];
            byte[] v = new byte[8 * 8];
            Array.Fill<byte>(y, 128);
            Array.Fill<byte>(u, 128);
            Array.Fill<byte>(v, 128);

            unsafe
            {
                fixed (byte* py = y)
                fixed (byte* pu = u)
                fixed (byte* pv = v)
                {
                    Assert.True(CoreBridge.PresentI420Frame(
                        renderer,
                        (IntPtr)py,
                        (IntPtr)pu,
                        (IntPtr)pv,
                        16,
                        8,
                        8,
                        16,
                        16));
                }
            }
        }
        finally
        {
            CoreBridge.DestroyRendererAsync(renderer);
        }
    }

    [Fact]
    public void DefersEngineRuntimeConstructionUntilWarmedAndFormatsStartupTimings()
    {
        using var bridge = new CoreBridge();
        Assert.False(bridge.IsEngineInitialized);

        bridge.WarmUpEngine();
        Assert.True(bridge.IsEngineInitialized);

        string json = StartupTimingLog.FormatEvent("window-activated", 42);
        using var doc = JsonDocument.Parse(json);
        Assert.Equal("startup-timing", doc.RootElement.GetProperty("event").GetString());
        Assert.Equal("window-activated", doc.RootElement.GetProperty("phase").GetString());
        Assert.Equal(42, doc.RootElement.GetProperty("ms").GetInt64());

        string tmpDir = Path.Combine(Path.GetTempPath(), $"rnr-startup-log-{Guid.NewGuid():N}");
        string logFile = Path.Combine(tmpDir, "startup.log");
        try
        {
            StartupTimingLog.Record("engine-and-library", 15, logFile);
            string contents = File.ReadAllText(logFile);
            Assert.Contains("engine-and-library", contents);
            Assert.Contains("startup-timing", contents);
        }
        finally
        {
            if (Directory.Exists(tmpDir)) Directory.Delete(tmpDir, recursive: true);
        }
    }

    [Fact]
    public async Task DetectsAndFormatsUiThreadHitchesInWatchdog()
    {
        string json = StartupTimingLog.FormatHitchEvent(312, 1450, pending: true);
        using (var doc = JsonDocument.Parse(json))
        {
            Assert.Equal("main-thread-hitch", doc.RootElement.GetProperty("event").GetString());
            Assert.Equal(312, doc.RootElement.GetProperty("blockedMs").GetInt64());
            Assert.Equal(1450, doc.RootElement.GetProperty("sinceLaunchMs").GetInt64());
            Assert.True(doc.RootElement.GetProperty("pending").GetBoolean());
        }

        string tmpDir = Path.Combine(Path.GetTempPath(), $"rnr-hitch-log-{Guid.NewGuid():N}");
        string logFile = Path.Combine(tmpDir, "startup.log");
        try
        {
            StartupTimingLog.RecordHitch(410, 2100, pending: false, logFile);
            string contents = File.ReadAllText(logFile);
            Assert.Contains("main-thread-hitch", contents);
            Assert.Contains("410", contents);
        }
        finally
        {
            if (Directory.Exists(tmpDir)) Directory.Delete(tmpDir, recursive: true);
        }

        var pendingUiQueue = new ConcurrentQueue<Action>();
        var events = new ConcurrentQueue<(long blockedMs, long sinceLaunchMs, bool pending)>();
        var sw = Stopwatch.StartNew();

        using var watchdog = new StartupHitchWatchdog(
            action =>
            {
                pendingUiQueue.Enqueue(action);
                return true;
            },
            sw,
            duration: TimeSpan.FromSeconds(5),
            pollInterval: TimeSpan.FromMilliseconds(15),
            hitchThreshold: TimeSpan.FromMilliseconds(35),
            onHitch: (blockedMs, sinceLaunchMs, pending) => events.Enqueue((blockedMs, sinceLaunchMs, pending)));

        // Keep the UI queue stalled until pending=true fires.
        for (int i = 0; i < 100 && !events.Any(e => e.pending); i++)
        {
            await Task.Delay(20);
        }
        Assert.Contains(events, e => e.pending && e.blockedMs >= 30);

        // Drain the stalled UI work and verify pending=false completion is recorded.
        while (pendingUiQueue.TryDequeue(out var work))
        {
            work();
        }
        for (int i = 0; i < 50 && !events.Any(e => !e.pending); i++)
        {
            await Task.Delay(20);
        }
        Assert.Contains(events, e => !e.pending && e.blockedMs >= 30);
    }
}
