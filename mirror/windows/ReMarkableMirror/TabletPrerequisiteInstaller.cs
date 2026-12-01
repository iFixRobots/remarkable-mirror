#nullable enable

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Security;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace ReMarkableMirror;

internal sealed class TabletPrerequisiteInstallException : Exception
{
    internal TabletPrerequisiteInstallException(
        TabletSetupStatus status,
        string userMessage,
        string diagnosticDetail)
        : base(userMessage)
    {
        Status = status;
        DiagnosticDetail = diagnosticDetail;
    }

    internal TabletSetupStatus Status { get; }
    internal string DiagnosticDetail { get; }
}

internal sealed record TabletPrerequisiteInstallOutcome(
    string? UntestedTabletSoftware,
    string DiagnosticsSummary);

/// <summary>
/// Stages and installs Mirror's pinned tablet prerequisites over verified USB SSH
/// directly from native .NET + Windows OpenSSH without requiring PowerShell 7.5.
/// </summary>
internal sealed class TabletPrerequisiteInstaller
{
    private const string RemoteHost = "root@10.11.99.1";
    private const string RequiredModel = "reMarkable Chiappa";
    private static readonly TimeSpan SshTimeout = TimeSpan.FromSeconds(15);
    private static readonly TimeSpan ScpTimeout = TimeSpan.FromSeconds(60);
    private static readonly TimeSpan InstallTimeout = TimeSpan.FromMinutes(3);

    private static readonly string[] ExpectedContractKeys =
    [
        "RMMIRROR_PREREQUISITES_SCHEMA",
        "RMMIRROR_TABLET_MODEL",
        "RMMIRROR_TABLET_INSTALL_TARGETS",
        "RMMIRROR_XOVI_RELEASE",
        "RMMIRROR_XOVI_ARCHIVE_SHA256",
        "RMMIRROR_PROBE_VERSION",
        "RMMIRROR_TRANSPORT_VERSION",
        "RMMIRROR_TRANSPORT_SCHEMA",
        "RMMIRROR_USB_CONNECTION_POLICY",
        "RMMIRROR_REQUIRED_EXTENSIONS",
    ];

    private static readonly Regex ContractLinePattern = new(
        @"^([A-Z0-9_]+)=([A-Za-z0-9.,/+_-]+)$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly Regex KeyValuePattern = new(
        @"^([A-Z_]+)=(.*)$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly Regex HexTokenPattern = new(
        @"^[0-9a-fA-F]{64}$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly Regex UnixRootPattern = new(
        @"^/dev/[A-Za-z0-9._/-]{1,240}$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly Regex OpaqueVersionPattern = new(
        @"^[A-Za-z0-9._+-]{1,64}$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly Regex KernelReleasePattern = new(
        @"^[A-Za-z0-9._+-]{1,128}$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private readonly SshRoute _route;
    private readonly DeviceProfileStore _profileStore;

    internal TabletPrerequisiteInstaller(
        SshRoute route,
        DeviceProfileStore profileStore)
    {
        _route = route;
        _profileStore = profileStore;
    }

    internal async Task<TabletPrerequisiteInstallOutcome> RunAsync(
        string componentsDirectory,
        bool recognizeOnly,
        CancellationToken cancellationToken)
    {
        var contractPath = Path.Combine(componentsDirectory, "rmmirror-prerequisites.env");
        Dictionary<string, string> contract;
        Dictionary<string, string> assetHashes;
        try
        {
            contract = ReadAndValidateContract(contractPath);
            assetHashes = VerifyAndHashAssets(componentsDirectory, contract);
        }
        catch (TabletPrerequisiteInstallException)
        {
            throw;
        }
        catch (Exception exception) when (exception is
            IOException or UnauthorizedAccessException or SecurityException or NotSupportedException)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.SetupFilesMissing,
                "This app package could not read its tablet setup files.",
                $"asset read error: {exception.GetType().Name}");
        }

        var usbRoute = OpenSshSetupClient.TryFindDirectUsbRoute()
            ?? throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.UsbUnavailable,
                "Connect the tablet directly by USB-C, keep it awake and unlocked, then try again.",
                "direct USB route unavailable before install");

        var sshOptions = BuildSshOptions(usbRoute.HostAddress);

        await VerifyTabletModelAsync(sshOptions, cancellationToken).ConfigureAwait(false);

        string? untestedSoftware = null;
        if (!recognizeOnly)
        {
            untestedSoftware = await StageAndInstallAsync(
                    componentsDirectory,
                    contract,
                    assetHashes,
                    sshOptions,
                    cancellationToken)
                .ConfigureAwait(false);
        }

        var wakeStateSchema = await VerifyWakeEndpointAsync(sshOptions, cancellationToken)
            .ConfigureAwait(false);
        var wakeToken = await ReadRemoteWakeTokenAsync(sshOptions, cancellationToken)
            .ConfigureAwait(false);
        var wakeTokenPath = WritePrivateWakeToken(wakeToken);

        var metadata = await ReadCapabilityMetadataAsync(sshOptions, cancellationToken)
            .ConfigureAwait(false);
        ValidateCapabilityContract(metadata, contract);

        string fingerprint;
        try
        {
            fingerprint = ReadPinnedHostFingerprint();
        }
        catch (TabletPrerequisiteInstallException)
        {
            throw;
        }
        catch (Exception exception) when (exception is
            IOException or UnauthorizedAccessException or SecurityException or FormatException)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.LocalCredentialFailure,
                "Could not read the single pinned tablet SSH identity.",
                $"known_hosts read error: {exception.GetType().Name}");
        }

        await EnableWifiSshAsync(sshOptions, cancellationToken).ConfigureAwait(false);

        try
        {
            PersistDeviceProfile(
                fingerprint,
                wakeTokenPath,
                wakeStateSchema,
                metadata);
        }
        catch (Exception exception) when (exception is
            IOException or UnauthorizedAccessException or SecurityException or ArgumentException or
            InvalidOperationException or InvalidDataException or NotSupportedException)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.VerificationFailed,
                "Mirror could not verify and save the completed tablet profile.",
                $"profile save error: {exception.GetType().Name}");
        }

        return new TabletPrerequisiteInstallOutcome(
            untestedSoftware,
            recognizeOnly ? "recognize completed natively" : "install completed natively");
    }

    private static Dictionary<string, string> ReadAndValidateContract(string contractPath)
    {
        if (!File.Exists(contractPath))
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.SetupFilesMissing,
                "This app package does not include the tablet setup contract.",
                "missing rmmirror-prerequisites.env");
        }

        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var line in File.ReadAllLines(contractPath, Encoding.UTF8))
        {
            var match = ContractLinePattern.Match(line);
            if (!match.Success || !values.TryAdd(match.Groups[1].Value, match.Groups[2].Value))
            {
                throw new TabletPrerequisiteInstallException(
                    TabletSetupStatus.SetupFilesMissing,
                    "This app package has a malformed tablet setup contract.",
                    "malformed rmmirror-prerequisites.env");
            }
        }

        var actualKeys = values.Keys.Order(StringComparer.Ordinal).ToArray();
        var expectedKeys = ExpectedContractKeys.Order(StringComparer.Ordinal).ToArray();
        if (!actualKeys.SequenceEqual(expectedKeys, StringComparer.Ordinal))
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.SetupFilesMissing,
                "This app package has unexpected fields in the tablet setup contract.",
                "unexpected keys in rmmirror-prerequisites.env");
        }

        return values;
    }

    private static Dictionary<string, string> VerifyAndHashAssets(
        string componentsDirectory,
        IReadOnlyDictionary<string, string> contract)
    {
        var filesLoopbackPath = Path.Combine(componentsDirectory, "rmmirror-files-loopback.so");
        VerifyArm64SharedObjectHeader(filesLoopbackPath);

        var xoviArchivePath = Path.Combine(componentsDirectory, "xovi-aarch64.tar.gz");
        var xoviHash = ComputeSha256Hex(xoviArchivePath);
        if (!string.Equals(xoviHash, contract["RMMIRROR_XOVI_ARCHIVE_SHA256"], StringComparison.Ordinal))
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.SetupFilesMissing,
                "This app package contains a corrupted Xovi archive.",
                "xovi archive digest mismatch");
        }

        var assetNames = new[]
        {
            "rmmirror-transport-wake",
            "rmmirror-transport-wake.service",
            "install-transport-wake.sh",
            "rmmirror-usb-sleep-guard.conf",
            "rmmirror-probe",
            "xovi-aarch64.tar.gz",
            "rmmirror-files-loopback.so",
            "install-mirror-prerequisites.sh",
            "rmmirror-prerequisites.env",
        };

        var hashes = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var name in assetNames)
        {
            var fullPath = Path.GetFullPath(Path.Combine(componentsDirectory, name));
            var info = new FileInfo(fullPath);
            if (!info.Exists || info.Length <= 0 ||
                (info.Attributes & FileAttributes.ReparsePoint) != 0)
            {
                throw new TabletPrerequisiteInstallException(
                    TabletSetupStatus.SetupFilesMissing,
                    "This app package does not include all required tablet setup files.",
                    $"invalid asset {name}");
            }
            hashes[name] = name == "xovi-aarch64.tar.gz" ? xoviHash : ComputeSha256Hex(fullPath);
        }

        return hashes;
    }

    private static void VerifyArm64SharedObjectHeader(string path)
    {
        Span<byte> header = stackalloc byte[20];
        using var stream = File.OpenRead(path);
        var read = stream.Read(header);
        if (read < header.Length ||
            header[0] != 0x7f || header[1] != 0x45 || header[2] != 0x4c || header[3] != 0x46 ||
            header[4] != 2 || header[5] != 1 ||
            BitConverter.ToUInt16(header.Slice(16, 2)) != 3 ||
            BitConverter.ToUInt16(header.Slice(18, 2)) != 183)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.SetupFilesMissing,
                "This app package contains an invalid Files loopback module.",
                "rmmirror-files-loopback.so is not ARM64 ELF");
        }
    }

    private static string ComputeSha256Hex(string path)
    {
        using var stream = File.OpenRead(path);
        return Convert.ToHexStringLower(SHA256.HashData(stream));
    }

    private string[] BuildSshOptions(IPAddress hostBindAddress) =>
    [
        "-F", "NUL",
        "-i", _route.IdentityFile,
        "-o", "BatchMode=yes",
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=yes",
        "-o", "HostKeyAlgorithms=ssh-ed25519",
        "-o", $"UserKnownHostsFile={SshRoute.QuoteOptionPath(_route.KnownHostsFile)}",
        "-o", "GlobalKnownHostsFile=NUL",
        "-o", $"HostKeyAlias={_route.HostKeyAlias}",
        "-o", "UpdateHostKeys=no",
        "-o", $"BindAddress={hostBindAddress}",
        "-o", "ConnectTimeout=5",
        "-o", "ServerAliveInterval=5",
        "-o", "ServerAliveCountMax=2",
    ];

    private async Task VerifyTabletModelAsync(
        string[] sshOptions,
        CancellationToken cancellationToken)
    {
        var command = $"""
            set -eu
            test "$(tr -d '\000' < /sys/firmware/devicetree/base/model)" = '{RequiredModel}'
            printf '%s\n' 'RMMIRROR_TABLET_SUPPORTED=1'
            """.ReplaceLineEndings("\n").Trim();

        var result = await RunCheckedSshAsync(
                sshOptions,
                command,
                SshTimeout,
                TabletSetupStatus.UnsupportedTablet,
                "This tablet model is not supported by this Mirror build.",
                cancellationToken)
            .ConfigureAwait(false);
        if (!ContainsMarkerLine(result.StandardOutput, "RMMIRROR_TABLET_SUPPORTED=1"))
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.UnsupportedTablet,
                "This tablet model is not supported by this Mirror build.",
                "missing RMMIRROR_TABLET_SUPPORTED marker");
        }
    }

    private async Task<string?> StageAndInstallAsync(
        string componentsDirectory,
        IReadOnlyDictionary<string, string> contract,
        IReadOnlyDictionary<string, string> assetHashes,
        string[] sshOptions,
        CancellationToken cancellationToken)
    {
        _ = contract;
        var remoteStage = $"/home/root/.rmmirror-transport-stage-{Guid.NewGuid():N}";
        var stageCreated = false;
        try
        {
            await RunCheckedSshAsync(
                    sshOptions,
                    $"set -eu; umask 077; test ! -e '{remoteStage}'; mkdir '{remoteStage}'; date +%s > '{remoteStage}/.rmmirror-stage-created'",
                    SshTimeout,
                    TabletSetupStatus.InstallationFailed,
                    "The tablet components could not be installed. Check the USB-C connection and try again.",
                    cancellationToken)
                .ConfigureAwait(false);
            stageCreated = true;

            foreach (var assetName in assetHashes.Keys)
            {
                var localPath = Path.Combine(componentsDirectory, assetName);
                await RunCheckedScpAsync(
                        sshOptions,
                        localPath,
                        $"{RemoteHost}:{remoteStage}/{assetName}",
                        cancellationToken)
                    .ConfigureAwait(false);
            }

            var installCommand = $"""
                set -eu
                stage='{remoteStage}'
                test "$(sha256sum "$stage/install-mirror-prerequisites.sh" | cut -d' ' -f1)" = '{assetHashes["install-mirror-prerequisites.sh"]}'
                chmod 0700 "$stage/install-mirror-prerequisites.sh"
                RMMIRROR_CONTRACT_SHA256='{assetHashes["rmmirror-prerequisites.env"]}' \
                RMMIRROR_TRANSPORT_WAKE_SHA256='{assetHashes["rmmirror-transport-wake"]}' \
                RMMIRROR_TRANSPORT_SERVICE_SHA256='{assetHashes["rmmirror-transport-wake.service"]}' \
                RMMIRROR_TRANSPORT_INSTALLER_SHA256='{assetHashes["install-transport-wake.sh"]}' \
                RMMIRROR_SLEEP_GUARD_SHA256='{assetHashes["rmmirror-usb-sleep-guard.conf"]}' \
                RMMIRROR_PROBE_SHA256='{assetHashes["rmmirror-probe"]}' \
                RMMIRROR_FILES_LOOPBACK_SHA256='{assetHashes["rmmirror-files-loopback.so"]}' \
                "$stage/install-mirror-prerequisites.sh"
                """.ReplaceLineEndings("\n").Trim();

            var installResult = await RunCheckedSshAsync(
                    sshOptions,
                    installCommand,
                    InstallTimeout,
                    TabletSetupStatus.InstallationFailed,
                    "The tablet components could not be installed. Check the USB-C connection and try again.",
                    cancellationToken)
                .ConfigureAwait(false);
            if (!ContainsMarkerLine(installResult.StandardOutput, "RMMIRROR_PREREQUISITES=installed"))
            {
                throw new TabletPrerequisiteInstallException(
                    TabletSetupStatus.InstallationFailed,
                    "The tablet components could not be installed. Check the USB-C connection and try again.",
                    "missing RMMIRROR_PREREQUISITES=installed marker");
            }

            return ExtractUntestedTabletSoftware(installResult.StandardError);
        }
        finally
        {
            if (stageCreated)
            {
                try
                {
                    var cleanupInfo = OpenSshSetupClient.CreateProcessStartInfo(
                        "ssh.exe",
                        [.. sshOptions, RemoteHost, $"rm -rf '{remoteStage}'"]);
                    await OpenSshSetupClient.RunChildAsync(
                            cleanupInfo,
                            SshTimeout,
                            CancellationToken.None)
                        .ConfigureAwait(false);
                }
                catch
                {
                }
            }
        }
    }

    private static async Task<string> VerifyWakeEndpointAsync(
        string[] sshOptions,
        CancellationToken cancellationToken)
    {
        const string command = """
            set -eu
            test "$(wc -c < /data/rmmirror/wake-token)" -eq 64
            LC_ALL=C grep -Eq '^[0-9a-fA-F]{64}$' /data/rmmirror/wake-token
            command -v busybox >/dev/null 2>&1
            token=$(cat /data/rmmirror/wake-token)
            {
              printf 'GET /v1/status HTTP/1.1\r\n'
              printf 'Host: 127.0.0.1:51337\r\n'
              printf 'Authorization: Bearer %s\r\n' "$token"
              printf 'Connection: close\r\n\r\n'
            } | busybox nc 127.0.0.1 51337
            """;

        var result = await RunCheckedSshAsync(
                sshOptions,
                command.ReplaceLineEndings("\n").Trim(),
                SshTimeout,
                TabletSetupStatus.TabletNotAwake,
                "The tablet stopped answering during setup. Wake it, unlock it once, keep USB-C connected, and try again.",
                cancellationToken)
            .ConfigureAwait(false);

        var response = result.StandardOutput;
        if (string.IsNullOrWhiteSpace(response) || response.Length > 8192)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.TabletNotAwake,
                "The tablet wake endpoint returned an invalid response.",
                "invalid wake status HTTP response length");
        }

        var boundaryLength = 4;
        var boundary = response.IndexOf("\r\n\r\n", StringComparison.Ordinal);
        if (boundary < 0)
        {
            boundary = response.IndexOf("\n\n", StringComparison.Ordinal);
            boundaryLength = 2;
        }
        if (boundary <= 0 || !response[..boundary].StartsWith("HTTP/1.1 200 ", StringComparison.Ordinal))
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.TabletNotAwake,
                "The tablet wake endpoint did not answer HTTP 200.",
                "wake status non-200");
        }

        var body = response[(boundary + boundaryLength)..];
        try
        {
            using var json = JsonDocument.Parse(body);
            var root = json.RootElement;
            if (!root.TryGetProperty("schema", out var schema) ||
                schema.GetString() != "rmmirror.wake/v1" ||
                !root.TryGetProperty("state", out var state) ||
                state.GetString() is not ("unlock_required" or "sleeping" or "ready" or "starting"))
            {
                throw new TabletPrerequisiteInstallException(
                    TabletSetupStatus.TabletNotAwake,
                    "The tablet wake endpoint returned an unexpected status.",
                    "unexpected wake status JSON");
            }
            return "rmmirror.wake/v1";
        }
        catch (JsonException)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.TabletNotAwake,
                "The tablet wake endpoint returned malformed status JSON.",
                "malformed wake status JSON");
        }
    }

    private static async Task<string> ReadRemoteWakeTokenAsync(
        string[] sshOptions,
        CancellationToken cancellationToken)
    {
        const string command = """
            set -eu
            test "$(wc -c < /data/rmmirror/wake-token)" -eq 64
            LC_ALL=C grep -Eq '^[0-9a-fA-F]{64}$' /data/rmmirror/wake-token
            cat /data/rmmirror/wake-token
            """;

        var result = await RunCheckedSshAsync(
                sshOptions,
                command.ReplaceLineEndings("\n").Trim(),
                SshTimeout,
                TabletSetupStatus.VerificationFailed,
                "Could not read the paired tablet wake token.",
                cancellationToken)
            .ConfigureAwait(false);

        var token = result.StandardOutput.Trim();
        if (!HexTokenPattern.IsMatch(token))
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.VerificationFailed,
                "Tablet returned an invalid wake token.",
                "invalid remote wake token format");
        }
        return token;
    }

    private static string WritePrivateWakeToken(string token)
    {
        try
        {
            var userProfile = Environment.GetFolderPath(
                Environment.SpecialFolder.UserProfile,
                Environment.SpecialFolderOption.DoNotVerify);
            var sshDir = Path.Combine(userProfile, ".ssh");
            var existed = Directory.Exists(sshDir);
            Directory.CreateDirectory(sshDir);
            var dirInfo = new DirectoryInfo(sshDir);
            if ((dirInfo.Attributes & FileAttributes.ReparsePoint) != 0)
            {
                throw new TabletPrerequisiteInstallException(
                    TabletSetupStatus.LocalCredentialFailure,
                    "Mirror could not create or verify its dedicated SSH key.",
                    ".ssh is a reparse point");
            }
            if (!existed)
            {
                DeviceProfileStore.ApplyCurrentUserOnlyAcl(dirInfo);
            }

            var tokenPath = Path.GetFullPath(Path.Combine(sshDir, "remarkable_chiappa_wake_token"));
            var tempPath = Path.Combine(sshDir, $".remarkable_chiappa_wake_token.{Guid.NewGuid():N}.tmp");
            try
            {
                using (var stream = new FileStream(
                    tempPath,
                    FileMode.CreateNew,
                    FileAccess.Write,
                    FileShare.None,
                    64,
                    FileOptions.WriteThrough))
                {
                    var tempInfo = new FileInfo(tempPath);
                    DeviceProfileStore.ApplyCurrentUserOnlyAcl(tempInfo);
                    if (!DeviceProfileStore.HasCurrentUserOnlyAcl(tempInfo))
                    {
                        throw new TabletPrerequisiteInstallException(
                            TabletSetupStatus.LocalCredentialFailure,
                            "Mirror could not secure the wake token file.",
                            "wake token temporary file failed ACL verification");
                    }
                    var bytes = Encoding.ASCII.GetBytes(token);
                    stream.Write(bytes, 0, bytes.Length);
                    stream.Flush(flushToDisk: true);
                }

                if (File.Exists(tokenPath))
                {
                    var existing = new FileInfo(tokenPath);
                    if ((existing.Attributes & FileAttributes.ReparsePoint) != 0)
                    {
                        throw new TabletPrerequisiteInstallException(
                            TabletSetupStatus.LocalCredentialFailure,
                            "Mirror refuses to replace an unsafe wake token path.",
                            "token path is reparse point");
                    }
                    DeviceProfileStore.ApplyCurrentUserOnlyAcl(existing);
                    File.Move(tempPath, tokenPath, overwrite: true);
                }
                else
                {
                    File.Move(tempPath, tokenPath);
                }

                var publishedInfo = new FileInfo(tokenPath);
                DeviceProfileStore.ApplyCurrentUserOnlyAcl(publishedInfo);
                if (!DeviceProfileStore.HasCurrentUserOnlyAcl(publishedInfo))
                {
                    throw new TabletPrerequisiteInstallException(
                        TabletSetupStatus.LocalCredentialFailure,
                        "Mirror could not verify permissions on the wake token file.",
                        "published wake token file failed ACL verification");
                }
                return tokenPath;
            }
            finally
            {
                try
                {
                    if (File.Exists(tempPath))
                    {
                        File.Delete(tempPath);
                    }
                }
                catch
                {
                }
            }
        }
        catch (TabletPrerequisiteInstallException)
        {
            throw;
        }
        catch (Exception exception) when (exception is
            IOException or UnauthorizedAccessException or SecurityException or
            InvalidOperationException or NotSupportedException)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.LocalCredentialFailure,
                "Mirror could not write the tablet wake token safely.",
                $"wake token write error: {exception.GetType().Name}");
        }
    }

    private static async Task<Dictionary<string, string>> ReadCapabilityMetadataAsync(
        string[] sshOptions,
        CancellationToken cancellationToken)
    {
        const string command = """
            set -eu
            boot_id=$(cat /proc/sys/kernel/random/boot_id)
            active_root=$(awk '$2 == "/" { print $1; exit }' /proc/mounts)
            image_version=$(sed -n 's/^IMG_VERSION=//p' /etc/os-release | head -n 1 | tr -d '"')
            os_build=$(sed -n 's/^VERSION_ID=//p' /etc/os-release | head -n 1 | tr -d '"')
            kernel_release=$(uname -r)
            companion_version=$(/usr/libexec/rmmirror-transport-wake --version)
            usb_connection_policy=$(sed -n 's/.*"usb_connection_policy":"\([^"]*\)".*/\1/p' /run/rmmirror-transport-wake.json | head -n 1)
            printf '%s\n' \
              "BOOT_ID=$boot_id" \
              "ACTIVE_ROOT=$active_root" \
              "IMAGE_VERSION=$image_version" \
              "OS_BUILD=$os_build" \
              "KERNEL_RELEASE=$kernel_release" \
              "COMPANION_VERSION=$companion_version" \
              "USB_CONNECTION_POLICY=$usb_connection_policy"
            """;

        var result = await RunCheckedSshAsync(
                sshOptions,
                command.ReplaceLineEndings("\n").Trim(),
                SshTimeout,
                TabletSetupStatus.VerificationFailed,
                "Could not inspect the tablet capability state.",
                cancellationToken)
            .ConfigureAwait(false);

        string[] expectedKeys =
        [
            "BOOT_ID",
            "ACTIVE_ROOT",
            "IMAGE_VERSION",
            "OS_BUILD",
            "KERNEL_RELEASE",
            "COMPANION_VERSION",
            "USB_CONNECTION_POLICY",
        ];

        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var line in result.StandardOutput.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            var match = KeyValuePattern.Match(line);
            if (!match.Success ||
                !expectedKeys.Contains(match.Groups[1].Value, StringComparer.Ordinal) ||
                !values.TryAdd(match.Groups[1].Value, match.Groups[2].Value))
            {
                throw new TabletPrerequisiteInstallException(
                    TabletSetupStatus.VerificationFailed,
                    "Tablet pairing metadata was malformed.",
                    "unexpected capability field");
            }
        }

        if (values.Count != expectedKeys.Length)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.VerificationFailed,
                "Tablet pairing metadata was incomplete.",
                "incomplete capability fields");
        }

        return values;
    }

    private static void ValidateCapabilityContract(
        IReadOnlyDictionary<string, string> metadata,
        IReadOnlyDictionary<string, string> contract)
    {
        if (!string.Equals(metadata["COMPANION_VERSION"], contract["RMMIRROR_TRANSPORT_VERSION"], StringComparison.Ordinal) ||
            !string.Equals(metadata["USB_CONNECTION_POLICY"], contract["RMMIRROR_USB_CONNECTION_POLICY"], StringComparison.Ordinal))
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.VerificationFailed,
                "Tablet transport capability does not match this Mirror build.",
                "transport version or usb policy mismatch");
        }

        if (!Guid.TryParseExact(metadata["BOOT_ID"], "D", out _) ||
            !UnixRootPattern.IsMatch(metadata["ACTIVE_ROOT"]) ||
            !OpaqueVersionPattern.IsMatch(metadata["IMAGE_VERSION"]) ||
            !OpaqueVersionPattern.IsMatch(metadata["OS_BUILD"]) ||
            !KernelReleasePattern.IsMatch(metadata["KERNEL_RELEASE"]) ||
            !OpaqueVersionPattern.IsMatch(metadata["COMPANION_VERSION"]))
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.VerificationFailed,
                "Tablet capability metadata was malformed.",
                "malformed capability metadata value");
        }
    }

    private string ReadPinnedHostFingerprint()
    {
        var hostKeyBlobs = new List<string>();
        foreach (var line in File.ReadAllLines(_route.KnownHostsFile, Encoding.UTF8))
        {
            var trimmed = line.Trim();
            if (trimmed.Length == 0 || trimmed.StartsWith('#'))
            {
                continue;
            }
            var fields = trimmed.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            if (fields.Length < 3 ||
                !string.Equals(fields[1], "ssh-ed25519", StringComparison.Ordinal))
            {
                continue;
            }
            if (!string.Equals(fields[0], _route.HostKeyAlias, StringComparison.Ordinal) &&
                !string.Equals(fields[0], $"[{_route.HostKeyAlias}]:22", StringComparison.Ordinal))
            {
                continue;
            }
            hostKeyBlobs.Add(fields[2]);
        }

        if (hostKeyBlobs.Count != 1)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.LocalCredentialFailure,
                "Could not read the single pinned tablet SSH identity.",
                $"expected 1 host key entry, found {hostKeyBlobs.Count}");
        }

        var keyBytes = Convert.FromBase64String(hostKeyBlobs[0]);
        var hash = SHA256.HashData(keyBytes);
        return "SHA256:" + Convert.ToBase64String(hash).TrimEnd('=');
    }

    private static async Task EnableWifiSshAsync(
        string[] sshOptions,
        CancellationToken cancellationToken)
    {
        const string command = """
            set -eu
            rm-ssh-over-wlan on >/dev/null
            # Some tablet software enables the socket without starting it.
            systemctl start dropbear-wlan.socket
            systemctl is-active --quiet dropbear-wlan.socket
            """;

        await RunCheckedSshAsync(
                sshOptions,
                command.ReplaceLineEndings("\n").Trim(),
                SshTimeout,
                TabletSetupStatus.WifiSshEnableFailed,
                "The tablet components are installed, but its Wi-Fi SSH listener would not start. Restart the tablet, unlock it once, then run setup again over USB-C.",
                cancellationToken)
            .ConfigureAwait(false);
    }

    private void PersistDeviceProfile(
        string fingerprint,
        string wakeTokenPath,
        string wakeStateSchema,
        IReadOnlyDictionary<string, string> metadata)
    {
        var carriedWifiHost = string.Empty;
        var carriedInterfaceId = string.Empty;
        var carriedNetworkIdentity = string.Empty;

        var existing = _profileStore.Load();
        if (existing.Status is DeviceProfileLoadStatus.Ready &&
            existing.Profile is { } prior &&
            string.Equals(prior.SshFingerprint, fingerprint, StringComparison.Ordinal) &&
            prior.HasWifiPairing &&
            !string.IsNullOrEmpty(prior.PairedWindowsInterfaceId) &&
            !string.IsNullOrEmpty(prior.PairedWindowsNetworkIdentity))
        {
            carriedWifiHost = prior.LastVerifiedWifiHost;
            carriedInterfaceId = prior.PairedWindowsInterfaceId;
            carriedNetworkIdentity = prior.PairedWindowsNetworkIdentity;
        }

        var profile = new DeviceProfile(
            Schema: DeviceProfile.CurrentSchema,
            SshHostKeyAlias: _route.HostKeyAlias,
            SshFingerprint: fingerprint,
            LastVerifiedWifiHost: carriedWifiHost,
            PairedWindowsInterfaceId: carriedInterfaceId,
            PairedWindowsNetworkIdentity: carriedNetworkIdentity,
            FilesTarget: new DeviceProfileFilesTarget("127.0.0.1", SshRoute.DefaultFilesTargetPort),
            TokenFileReference: wakeTokenPath,
            LastVerified: new DeviceProfileVerification(
                VerifiedAtUtc: DateTimeOffset.UtcNow,
                BootId: metadata["BOOT_ID"],
                ActiveRoot: metadata["ACTIVE_ROOT"],
                OsVersion: $"IMG_VERSION={metadata["IMAGE_VERSION"]};VERSION_ID={metadata["OS_BUILD"]}",
                KernelRelease: metadata["KERNEL_RELEASE"],
                WakeCapabilitySchema: wakeStateSchema,
                CompanionVersion: metadata["COMPANION_VERSION"]));

        _profileStore.Save(profile);
    }

    private static async Task<ChildProcessResult> RunCheckedSshAsync(
        string[] sshOptions,
        string remoteCommand,
        TimeSpan timeout,
        TabletSetupStatus failureStatus,
        string failureMessage,
        CancellationToken cancellationToken)
    {
        var info = OpenSshSetupClient.CreateProcessStartInfo(
            "ssh.exe",
            [.. sshOptions, RemoteHost, remoteCommand]);
        ChildProcessResult result;
        try
        {
            result = await OpenSshSetupClient.RunChildAsync(info, timeout, cancellationToken)
                .ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            throw new TabletPrerequisiteInstallException(
                failureStatus,
                failureMessage,
                "ssh timed out");
        }
        if (!result.Started)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.OpenSshUnavailable,
                "Windows OpenSSH Client is required for setup.",
                "ssh.exe failed to start");
        }
        if (result.ExitCode != 0)
        {
            throw new TabletPrerequisiteInstallException(
                failureStatus,
                failureMessage,
                $"ssh exit {result.ExitCode}: {Tail(result.StandardError)}");
        }
        return result;
    }

    private static async Task RunCheckedScpAsync(
        string[] sshOptions,
        string localPath,
        string remoteDestination,
        CancellationToken cancellationToken)
    {
        var info = OpenSshSetupClient.CreateProcessStartInfo(
            "scp.exe",
            ["-O", "-q", .. sshOptions, localPath, remoteDestination]);
        ChildProcessResult result;
        try
        {
            result = await OpenSshSetupClient.RunChildAsync(info, ScpTimeout, cancellationToken)
                .ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.InstallationFailed,
                "Could not transfer the setup files to the tablet.",
                "scp timed out");
        }
        if (!result.Started)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.OpenSshUnavailable,
                "Windows OpenSSH Client is required for setup.",
                "scp.exe failed to start");
        }
        if (result.ExitCode != 0)
        {
            throw new TabletPrerequisiteInstallException(
                TabletSetupStatus.InstallationFailed,
                "Could not transfer the setup files to the tablet.",
                $"scp exit {result.ExitCode}: {Tail(result.StandardError)}");
        }
    }

    private static bool ContainsMarkerLine(string output, string marker)
    {
        foreach (var line in output.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            if (string.Equals(line.Trim(), marker, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    private static string? ExtractUntestedTabletSoftware(string standardError)
    {
        const string Marker = "rmmirror-prerequisite: tablet_software_untested:";
        foreach (var line in standardError.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            var markerIndex = line.IndexOf(Marker, StringComparison.Ordinal);
            if (markerIndex < 0)
            {
                continue;
            }
            var pair = line[(markerIndex + Marker.Length)..].Trim();
            if (pair.Length is > 0 and <= 64 && !pair.Any(char.IsControl))
            {
                return pair;
            }
        }
        return null;
    }

    private static string Tail(string text)
    {
        var flattened = text.Replace("\r", " ").Replace("\n", " / ").Trim();
        return flattened.Length <= 200 ? flattened : flattened[^200..];
    }
}
