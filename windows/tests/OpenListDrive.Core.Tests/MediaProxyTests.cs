using System.Net;
using System.Net.Sockets;
using OpenListDrive.Service;
using Xunit;

namespace OpenListDrive.Core.Tests;

public sealed class MediaProxyTests
{
    [Fact]
    public async Task DsmProxyPreservesRangesAndStopsBeforeRedirect()
    {
        using var port = new TcpListener(IPAddress.Loopback, 0);
        port.Start();
        var url = $"http://127.0.0.1:{((IPEndPoint)port.LocalEndpoint).Port}/media/";
        port.Stop();
        using var origin = new HttpListener();
        origin.Prefixes.Add(url);
        origin.Start();
        using var proxy = new LocalMediaStreamProxy();
        using var client = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false, UseProxy = false })
            { Timeout = TimeSpan.FromSeconds(10) };
        var stream = proxy.RegisterExternalStreamUri(new Uri(url), new Dictionary<string, string> {
            ["Cookie"] = "id=fixture", ["X-SYNO-TOKEN"] = "fixture"
        }, "clip.mp4");
        using var request = new HttpRequestMessage(HttpMethod.Get, stream);
        request.Headers.Range = new System.Net.Http.Headers.RangeHeaderValue(2, 4);
        var pending = client.SendAsync(request);
        var range = await origin.GetContextAsync().WaitAsync(TimeSpan.FromSeconds(8));
        Assert.Equal("id=fixture", range.Request.Headers["Cookie"]);
        Assert.Equal("fixture", range.Request.Headers["X-SYNO-TOKEN"]);
        Assert.Equal("bytes=2-4", range.Request.Headers["Range"]);
        range.Response.StatusCode = 206;
        range.Response.AddHeader("Content-Range", "bytes 2-4/10");
        range.Response.Close(new byte[] {2, 3, 4}, true);
        using var reply = await pending;
        Assert.Equal(HttpStatusCode.PartialContent, reply.StatusCode);
        Assert.Equal("bytes 2-4/10", reply.Content.Headers.ContentRange?.ToString());
        Assert.Equal(new byte[] {2, 3, 4}, await reply.Content.ReadAsByteArrayAsync());

        var second = client.GetAsync(stream);
        var redirect = await origin.GetContextAsync().WaitAsync(TimeSpan.FromSeconds(8));
        redirect.Response.Redirect(url + "other");
        redirect.Response.Close();
        using var blocked = await second;
        Assert.Equal(HttpStatusCode.BadGateway, blocked.StatusCode);
        Assert.Null(blocked.Headers.Location);
    }
}
