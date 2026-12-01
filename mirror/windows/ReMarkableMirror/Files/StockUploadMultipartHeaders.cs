using System;
using System.IO;
using System.Net.Http;
using System.Text;

namespace ReMarkableMirror.Files;

internal static class StockUploadMultipartHeaders
{
    internal static string SanitizeFileName(string rawFileName)
    {
        var unquoted = (rawFileName ?? string.Empty).Trim().Trim('"');
        var ext = Path.GetExtension(unquoted);
        var stem = ext.Length > 0
            ? unquoted[..^ext.Length]
            : unquoted;
        var cleanStem = SanitizeAsciiToken(stem);
        if (string.IsNullOrEmpty(cleanStem))
        {
            cleanStem = "reMarkable-document";
        }
        var cleanExt = SanitizeAsciiToken(ext);
        return cleanStem + cleanExt;
    }

    internal static void Normalize(HttpContent fileContent, string? rawFileName = null)
    {
        var disposition = fileContent.Headers.ContentDisposition
            ?? throw new InvalidOperationException("The multipart file disposition is missing.");
        var candidateFileName = rawFileName ?? disposition.FileNameStar ?? disposition.FileName;
        if (string.IsNullOrWhiteSpace(candidateFileName))
        {
            throw new InvalidOperationException("The multipart filename is missing.");
        }

        // Sanitize quotes, backslashes, control chars, and non-ASCII runes before
        // formatting the header so .NET never MIME-encodes into "=?utf-8?B?..."
        // strings that Xochitl's stock importer rejects or misnames.
        var safeFileName = SanitizeFileName(candidateFileName);

        // Xochitl's stock importer expects browser-style quoted parameters
        // and does not recognize .NET's filename* extension.
        disposition.Name = "\"file\"";
        disposition.FileName = $"\"{safeFileName}\"";
        disposition.FileNameStar = null;
    }

    private static string SanitizeAsciiToken(string value)
    {
        var builder = new StringBuilder(value.Length);
        foreach (var rune in value.Normalize(NormalizationForm.FormKD).EnumerateRunes())
        {
            if (rune.Value is < 0x20 or >= 0x7F)
            {
                continue;
            }
            var ch = (char)rune.Value;
            builder.Append(ch is '"' or '\\' or ';' ? '-' : ch);
        }
        return builder.ToString().Trim();
    }
}
