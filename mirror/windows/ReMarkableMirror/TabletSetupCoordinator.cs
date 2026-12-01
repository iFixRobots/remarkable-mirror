using System.Diagnostics;
using System.Security;

namespace ReMarkableMirror;

/// <summary>
/// Runs one owner-requested first-time setup attempt. Construction and local
/// readiness checks never contact the tablet.
/// </summary>
public sealed class TabletSetupCoordinator
{
    private static readonly string[] RequiredComponentFiles =
    [
        "install-mirror-prerequisites.sh",
        "install-transport-wake.sh",
        "rmmirror-files-loopback.so",
        "rmmirror-prerequisites.env",
        "rmmirror-probe",
        "rmmirror-transport-wake",
        "rmmirror-transport-wake.service",
        "rmmirror-usb-sleep-guard.conf",
        "xovi-aarch64.tar.gz",
    ];

    private static readonly TimeSpan AttemptFloor = TimeSpan.FromSeconds(1.5);

    private readonly SemaphoreSlim _runGate = new(1, 1);
    private readonly DeviceProfileStore _profileStore = new();
    private readonly OpenSshSetupClient _ssh = new();
    private long _lastAttemptTimestamp;
    private bool _hasAttempt;

    public async Task<TabletSetupResult> RunAsync(
        string? oneTimePassword,
        bool forceRepair = false,
        IProgress<TabletSetupPhase>? progress = null,
        Action<string>? diagnostics = null,
        CancellationToken cancellationToken = default)
    {
        if (!await _runGate.WaitAsync(0, cancellationToken).ConfigureAwait(false))
        {
            return Result(TabletSetupStatus.AlreadyRunning);
        }

        try
        {
            // Floor between attempts so rapid retries cannot flood the
            // tablet's SSH service with connection churn.
            if (_hasAttempt)
            {
                var sinceLastAttempt = Stopwatch.GetElapsedTime(_lastAttemptTimestamp);
                if (sinceLastAttempt < AttemptFloor)
                {
                    await Task.Delay(AttemptFloor - sinceLastAttempt, cancellationToken)
                        .ConfigureAwait(false);
                }
            }
            _lastAttemptTimestamp = Stopwatch.GetTimestamp();
            _hasAttempt = true;

            if (!TryResolveBundle(out var componentsDirectory))
            {
                return Result(TabletSetupStatus.SetupFilesMissing);
            }

            progress?.Report(TabletSetupPhase.CheckingUsb);
            progress?.Report(TabletSetupPhase.PairingComputer);
            var authorizationTimer = Stopwatch.StartNew();
            var authorization = await _ssh.AuthorizeAsync(
                    oneTimePassword,
                    cancellationToken)
                .ConfigureAwait(false);
            diagnostics?.Invoke(
                $"authorization: {authorization} in {authorizationTimer.ElapsedMilliseconds}ms");
            var authorizationFailure = MapAuthorizationFailure(authorization);
            if (authorizationFailure is not null)
            {
                return authorizationFailure;
            }

            var readyProbe = await ProbeTabletAsync(cancellationToken).ConfigureAwait(false);
            diagnostics?.Invoke(DescribeProbe(readyProbe));
            var tabletAlreadyReady =
                readyProbe.State is PassiveRouteProbeState.Authenticated &&
                readyProbe.Capability is { MeetsRuntimeContract: true };

            var installer = new TabletPrerequisiteInstaller(
                new SshRoute("10.11.99.1"),
                _profileStore);

            if (!forceRepair && tabletAlreadyReady)
            {
                diagnostics?.Invoke("setup path: recognize, tablet already provisioned");
                var recognizeTimer = Stopwatch.StartNew();
                try
                {
                    var outcome = await installer.RunAsync(
                            componentsDirectory,
                            recognizeOnly: true,
                            cancellationToken)
                        .ConfigureAwait(false);
                    diagnostics?.Invoke(
                        $"recognize: {outcome.DiagnosticsSummary} in {recognizeTimer.ElapsedMilliseconds}ms");
                }
                catch (TabletPrerequisiteInstallException exception)
                {
                    diagnostics?.Invoke($"recognize failed: {exception.DiagnosticDetail}");
                    return new TabletSetupResult(exception.Status, exception.Message);
                }

                var recognizedProfile = _profileStore.Load();
                diagnostics?.Invoke($"device profile: {recognizedProfile.Status}");
                return recognizedProfile.Status switch
                {
                    DeviceProfileLoadStatus.Ready => Result(TabletSetupStatus.Ready),
                    _ => Result(TabletSetupStatus.VerificationFailed),
                };
            }

            diagnostics?.Invoke(forceRepair
                ? "setup path: repair install"
                : "setup path: full install");
            progress?.Report(TabletSetupPhase.InstallingTabletComponents);
            var installTimer = Stopwatch.StartNew();
            string? untestedTabletSoftware;
            try
            {
                var outcome = await installer.RunAsync(
                        componentsDirectory,
                        recognizeOnly: false,
                        cancellationToken)
                    .ConfigureAwait(false);
                untestedTabletSoftware = outcome.UntestedTabletSoftware;
                diagnostics?.Invoke(
                    $"install: {outcome.DiagnosticsSummary} in {installTimer.ElapsedMilliseconds}ms");
            }
            catch (TabletPrerequisiteInstallException exception)
            {
                diagnostics?.Invoke($"install failed: {exception.DiagnosticDetail}");
                return new TabletSetupResult(exception.Status, exception.Message);
            }

            progress?.Report(TabletSetupPhase.VerifyingSetup);
            var profile = _profileStore.Load();
            diagnostics?.Invoke($"device profile: {profile.Status}");
            if (profile.Status is DeviceProfileLoadStatus.Ready)
            {
                return Result(TabletSetupStatus.Ready) with
                {
                    UntestedTabletSoftware = untestedTabletSoftware,
                };
            }
            return Result(TabletSetupStatus.VerificationFailed) with
            {
                UntestedTabletSoftware = untestedTabletSoftware,
            };
        }
        catch (OperationCanceledException)
        {
            return Result(TabletSetupStatus.Cancelled);
        }
        finally
        {
            _runGate.Release();
        }
    }

    private static TabletSetupResult? MapAuthorizationFailure(
        OpenSshAuthorizationResult authorization) => authorization switch
    {
        OpenSshAuthorizationResult.Authorized => null,
        OpenSshAuthorizationResult.UsbUnavailable => Result(TabletSetupStatus.UsbUnavailable),
        OpenSshAuthorizationResult.PasswordRequired => Result(TabletSetupStatus.PasswordRequired),
        OpenSshAuthorizationResult.PasswordRejected => Result(TabletSetupStatus.PasswordRejected),
        OpenSshAuthorizationResult.AuthorizationTimedOut =>
            Result(TabletSetupStatus.TabletNotAwake),
        OpenSshAuthorizationResult.HostIdentityRejected =>
            Result(TabletSetupStatus.HostIdentityRejected),
        OpenSshAuthorizationResult.UnsupportedTablet =>
            Result(TabletSetupStatus.UnsupportedTablet),
        OpenSshAuthorizationResult.OpenSshUnavailable =>
            Result(TabletSetupStatus.OpenSshUnavailable),
        OpenSshAuthorizationResult.KeyProofFailed or
        OpenSshAuthorizationResult.LocalCredentialFailure =>
            Result(TabletSetupStatus.LocalCredentialFailure),
        _ => Result(TabletSetupStatus.VerificationFailed),
    };

    private static async Task<PassiveRouteProbeResult> ProbeTabletAsync(
        CancellationToken cancellationToken) =>
        await new PassiveRouteProbe(new SshRoute("10.11.99.1"))
            .ProbeAsync(cancellationToken)
            .ConfigureAwait(false);

    private static string DescribeProbe(PassiveRouteProbeResult probe)
    {
        if (probe.Capability is { } capability)
        {
            return $"tablet probe: {probe.State}, model '{capability.TabletModel}', " +
                $"os {capability.OsVersion}+{capability.OsBuild}, " +
                $"probe {capability.ProbeVersion}, transport {capability.TransportVersion} " +
                $"active={capability.TransportActive}, wake healthy={capability.WakeEndpointHealthy}, " +
                $"xovi {capability.XoviVersion}, " +
                $"contract {(capability.MeetsRuntimeContract ? "met" : "not met")}";
        }
        return $"tablet probe: {probe.State}, {probe.Detail}";
    }

    private static bool TryResolveBundle(out string componentsDirectory)
    {
        var root = Path.Combine(AppContext.BaseDirectory, "TabletPrerequisites");
        componentsDirectory = Path.Combine(root, "components");

        try
        {
            if (!IsSafeDirectory(root) ||
                !IsSafeDirectory(componentsDirectory))
            {
                return false;
            }

            var actualComponents = Directory.EnumerateFiles(componentsDirectory)
                .Select(Path.GetFileName)
                .Order(StringComparer.Ordinal)
                .ToArray();
            if (!actualComponents.SequenceEqual(
                    RequiredComponentFiles.Order(StringComparer.Ordinal),
                    StringComparer.Ordinal))
            {
                return false;
            }
            foreach (var name in RequiredComponentFiles)
            {
                if (!IsSafeFile(Path.Combine(componentsDirectory, name)))
                {
                    return false;
                }
            }
            return true;
        }
        catch (Exception exception) when (exception is
            IOException or
            UnauthorizedAccessException or
            SecurityException or
            NotSupportedException)
        {
            return false;
        }
    }

    private static bool IsSafeDirectory(string path)
    {
        var directory = new DirectoryInfo(path);
        return directory.Exists &&
            (directory.Attributes & FileAttributes.ReparsePoint) == 0;
    }

    private static bool IsSafeFile(string path)
    {
        var file = new FileInfo(path);
        return file.Exists &&
            file.Length > 0 &&
            (file.Attributes & FileAttributes.ReparsePoint) == 0;
    }

    private static TabletSetupResult Result(TabletSetupStatus status) =>
        new(status, status switch
        {
            TabletSetupStatus.Ready => "Setup is complete. Choose USB-C or Wi-Fi to connect.",
            TabletSetupStatus.AlreadyRunning => "Setup is already running.",
            TabletSetupStatus.Cancelled => "Setup was cancelled. Nothing will retry automatically.",
            TabletSetupStatus.SetupFilesMissing =>
                "This app package does not include the tablet setup files.",
            TabletSetupStatus.UsbUnavailable =>
                "Connect the tablet directly by USB-C, keep it awake and unlocked, then try again.",
            TabletSetupStatus.PasswordRequired =>
                "Enter the one-time Developer Mode password to authorize this computer.",
            TabletSetupStatus.PasswordRejected =>
                "The tablet did not accept that Developer Mode password.",
            TabletSetupStatus.HostIdentityRejected =>
                "The connected tablet does not match the SSH identity already trusted by this computer.",
            TabletSetupStatus.UnsupportedTablet =>
                "This tablet model is not supported by this Mirror build.",
            TabletSetupStatus.OpenSshUnavailable =>
                "Windows OpenSSH Client is required for setup.",
            TabletSetupStatus.PowerShellUnavailable =>
                "PowerShell 7.5 or newer is required for setup.",
            TabletSetupStatus.LocalCredentialFailure =>
                "Mirror could not create or verify its dedicated SSH key.",
            TabletSetupStatus.InstallationFailed =>
                "The tablet components could not be installed. Check the USB-C connection and try again.",
            TabletSetupStatus.WifiSshEnableFailed =>
                "The tablet components are installed, but its Wi-Fi SSH listener would not start. Restart the tablet, unlock it once, then run setup again over USB-C.",
            TabletSetupStatus.TabletNotAwake =>
                "The tablet stopped answering during setup. Wake it, unlock it once, keep USB-C connected, and try again.",
            _ => "Mirror could not verify the completed tablet setup.",
        });
}

public enum TabletSetupPhase
{
    CheckingUsb,
    PairingComputer,
    InstallingTabletComponents,
    VerifyingSetup,
}

public enum TabletSetupStatus
{
    Ready,
    AlreadyRunning,
    Cancelled,
    SetupFilesMissing,
    UsbUnavailable,
    PasswordRequired,
    PasswordRejected,
    HostIdentityRejected,
    UnsupportedTablet,
    OpenSshUnavailable,
    PowerShellUnavailable,
    LocalCredentialFailure,
    InstallationFailed,
    WifiSshEnableFailed,
    TabletNotAwake,
    VerificationFailed,
}

public sealed record TabletSetupResult(
    TabletSetupStatus Status,
    string Message,
    string? UntestedTabletSoftware = null)
{
    public bool IsReady => Status is TabletSetupStatus.Ready;
}
