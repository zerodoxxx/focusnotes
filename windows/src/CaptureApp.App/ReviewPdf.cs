using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using CaptureApp.Platform.Shell;

namespace CaptureApp.App;

internal static class ReviewPdf
{
    // Query the user's .pdf association. Never interpret a command line from a note or the registry.
    [DllImport("shlwapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int AssocQueryStringW(uint flags, uint kind, string association, string verb,
        StringBuilder output, ref uint length);

    internal static ProcessStartInfo? PageRequest(string reader, string path, int page)
    {
        if (page is < 1 or > 999999 || !Path.IsPathFullyQualified(reader) || !Path.IsPathFullyQualified(path)) return null;
        var number = page.ToString(CultureInfo.InvariantCulture);
        var request = new ProcessStartInfo(reader) { UseShellExecute = false };
        switch (Path.GetFileName(reader).ToLowerInvariant())
        {
            case "sumatrapdf.exe":
                request.ArgumentList.Add("-page");
                request.ArgumentList.Add(number);
                request.ArgumentList.Add(path);
                break;
            case "acrord32.exe":
            case "acrobat.exe":
                request.ArgumentList.Add("/A");
                request.ArgumentList.Add("page=" + number);
                request.ArgumentList.Add(path);
                break;
            case "chrome.exe":
            case "msedge.exe":
                request.ArgumentList.Add(new Uri(path).AbsoluteUri + "#page=" + number);
                break;
            default: return null;
        }
        return request;
    }

    internal static void Open(string validatedPath, int? page)
    {
        if (page is { } value)
        {
            const uint executable = 2; // ASSOCSTR_EXECUTABLE
            uint length = 32768;
            var reader = new StringBuilder((int)length);
            if (AssocQueryStringW(0, executable, ".pdf", "open", reader, ref length) == 0
                && PageRequest(reader.ToString(), validatedPath, value) is { } request)
            {
                try
                {
                    using var process = Process.Start(request);
                    if (process is not null) return;
                }
                catch (Win32Exception) { } // The registered handler may have moved. Use normal shell dispatch.
            }
        }
        ExplorerShell.Open(validatedPath)?.Dispose();
    }
}
