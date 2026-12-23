using System.Net.Http.Headers;
using System.Text;
using System.Xml.Linq;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;

namespace OpenListDrive.SDK;

/// <summary>
/// Standalone RFC 4918 WebDAV client (PROPFIND / MKCOL / PUT / GET / MOVE / DELETE)
/// for connecting third-party WebDAV servers alongside OpenList instances.
/// </summary>
public sealed class WebDavClient : IDisposable
{
    private readonly HttpClient _http;
    public Uri BaseUri { get; }

    public WebDavClient(Uri baseUri, string username, string password, int timeoutSeconds = 30)
    {
        BaseUri = baseUri;
        _http = new HttpClient { BaseAddress = baseUri, Timeout = TimeSpan.FromSeconds(Math.Max(10, timeoutSeconds)) };
        if (!string.IsNullOrEmpty(username))
        {
            var auth = Convert.ToBase64String(Encoding.UTF8.GetBytes($"{username}:{password}"));
            _http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Basic", auth);
        }
    }

    public void Dispose() => _http.Dispose();

    public async Task<bool> PingAsync(CancellationToken ct = default)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Options, "");
            using var resp = await _http.SendAsync(req, ct);
            return (int)resp.StatusCode < 400;
        }
        catch { return false; }
    }

    public async Task<DirectoryListing> ListDirectoryAsync(string path, CancellationToken ct = default)
    {
        var norm = OpenListPath.Normalize(path);
        using var req = new HttpRequestMessage(new HttpMethod("PROPFIND"), BuildRelativeUri(norm, trailingSlash: true));
        req.Headers.Add("Depth", "1");
        req.Content = new StringContent(
            """<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:allprop/></d:propfind>""",
            Encoding.UTF8, "application/xml");

        using var resp = await _http.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
        var xml = await resp.Content.ReadAsStringAsync(ct);
        var items = ParseMultiStatus(xml, norm);
        return new DirectoryListing(norm, items, items.Count, "WebDav", true);
    }

    public async Task MkdirAsync(string path, CancellationToken ct = default)
    {
        using var req = new HttpRequestMessage(new HttpMethod("MKCOL"), BuildRelativeUri(path, trailingSlash: true));
        using var resp = await _http.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
    }

    public async Task UploadFileAsync(string localPath, string remotePath, CancellationToken ct = default)
    {
        await using var fs = new FileStream(localPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 256 * 1024, useAsync: true);
        using var req = new HttpRequestMessage(HttpMethod.Put, BuildRelativeUri(remotePath, trailingSlash: false))
        {
            Content = new StreamContent(fs)
        };
        using var resp = await _http.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
    }

    public async Task DownloadFileAsync(string remotePath, string destinationPath, CancellationToken ct = default)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(destinationPath)!);
        using var resp = await _http.GetAsync(BuildRelativeUri(remotePath, trailingSlash: false), HttpCompletionOption.ResponseHeadersRead, ct);
        resp.EnsureSuccessStatusCode();
        var tmp = destinationPath + ".openlistdrive.tmp";
        await using (var remote = await resp.Content.ReadAsStreamAsync(ct))
        await using (var fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None, 256 * 1024, useAsync: true))
        {
            await remote.CopyToAsync(fs, ct);
        }
        File.Move(tmp, destinationPath, overwrite: true);
    }

    public async Task MoveAsync(string fromPath, string toPath, CancellationToken ct = default)
    {
        using var req = new HttpRequestMessage(new HttpMethod("MOVE"), BuildRelativeUri(fromPath, trailingSlash: false));
        req.Headers.Add("Destination", new Uri(BaseUri, BuildRelativeUri(toPath, trailingSlash: false)).AbsoluteUri);
        req.Headers.Add("Overwrite", "T");
        using var resp = await _http.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
    }

    public async Task RemoveAsync(string path, CancellationToken ct = default)
    {
        using var req = new HttpRequestMessage(HttpMethod.Delete, BuildRelativeUri(path, trailingSlash: false));
        using var resp = await _http.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
    }

    private string BuildRelativeUri(string path, bool trailingSlash)
    {
        var norm = OpenListPath.Normalize(path).TrimStart('/');
        var encoded = string.Join("/", norm.Split('/', StringSplitOptions.RemoveEmptyEntries).Select(Uri.EscapeDataString));
        return trailingSlash && !string.IsNullOrEmpty(encoded) ? encoded + "/" : encoded;
    }

    private static List<RemoteFileItem> ParseMultiStatus(string xml, string parentPath)
    {
        var items = new List<RemoteFileItem>();
        var doc = XDocument.Parse(xml);
        XNamespace dav = "DAV:";
        foreach (var resp in doc.Descendants(dav + "response"))
        {
            var hrefRaw = resp.Element(dav + "href")?.Value ?? "";
            var decoded = Uri.UnescapeDataString(hrefRaw).TrimEnd('/');
            var name = decoded.Split('/', StringSplitOptions.RemoveEmptyEntries).LastOrDefault() ?? "";
            if (string.IsNullOrEmpty(name)) continue;

            var itemPath = OpenListPath.Join(parentPath, name);
            if (string.Equals(itemPath, OpenListPath.Normalize(parentPath), StringComparison.OrdinalIgnoreCase))
                continue;

            var prop = resp.Descendants(dav + "prop").FirstOrDefault();
            var isDir = prop?.Element(dav + "resourcetype")?.Element(dav + "collection") is not null;
            long.TryParse(prop?.Element(dav + "getcontentlength")?.Value, out var size);
            DateTimeOffset.TryParse(prop?.Element(dav + "getlastmodified")?.Value, out var mod);

            items.Add(new RemoteFileItem(name, itemPath, parentPath, size, isDir, mod == default ? null : mod, null, Provider: "WebDav", CanWrite: true));
        }
        return items;
    }
}
