namespace OpenListDrive.SDK;

public enum OpenListErrorKind
{
    InvalidUrl,
    NetworkError,
    AuthExpired,
    PermissionDenied,
    NotFound,
    AlreadyExists,
    ServerError,
    DecodingError,
    UploadVerificationFailed,
    ChecksumMismatch,
    DriverUnsupported,
    Cancelled
}

/// <summary>
/// Strict OpenList error taxonomy (100% parity with macOS OpenListError).
/// Critically separates OpenList's `code=500 "object not found"` from transient network/5xx errors
/// so the SyncEngine NEVER misinterprets a network outage or server error as remote file deletion.
/// </summary>
public sealed class OpenListException : Exception
{
    public OpenListErrorKind Kind { get; }
    public int? ApiCode { get; }

    public bool IsConfirmedNotFound => Kind == OpenListErrorKind.NotFound;
    public bool IsAuthFailure => Kind == OpenListErrorKind.AuthExpired;
    public bool IsNetworkOrTransient => Kind is OpenListErrorKind.NetworkError or OpenListErrorKind.ServerError;

    public OpenListException(OpenListErrorKind kind, string message, int? apiCode = null, Exception? inner = null)
        : base(message, inner)
    {
        Kind = kind;
        ApiCode = apiCode;
    }

    public static OpenListException FromApiResponse(int code, string? message)
    {
        var msg = message ?? "unknown error";
        var lower = msg.ToLowerInvariant();
        if (code == 401 || lower.Contains("token is expired") || lower.Contains("unauthorized") || lower.Contains("invalid token"))
            return new(OpenListErrorKind.AuthExpired, $"认证已失效 ({code}): {msg}", code);

        if (code == 403 && (lower.Contains("exist") || lower.Contains("already")))
            return new(OpenListErrorKind.AlreadyExists, $"云端已存在同名对象: {msg}", code);

        if (code == 403)
            return new(OpenListErrorKind.PermissionDenied, $"权限不足 ({code}): {msg}", code);

        if (code == 404 || lower.Contains("object not found") || lower.Contains("no such file") || lower.Contains("not found"))
            return new(OpenListErrorKind.NotFound, $"云端对象不存在: {msg}", code);

        if (lower.Contains("not implement") || lower.Contains("unsupported") || lower.Contains("read-only"))
            return new(OpenListErrorKind.DriverUnsupported, $"当前存储驱动不支持该操作: {msg}", code);

        return new(OpenListErrorKind.ServerError, $"服务端错误 ({code}): {msg}", code);
    }
}

public static class OpenListDateParser
{
    public static DateTimeOffset? Parse(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        if (DateTimeOffset.TryParse(raw, System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.RoundtripKind, out var dto))
        {
            return dto;
        }
        return null;
    }
}

/// <summary>
/// Token-bucket streaming bandwidth throttle (bytes/second; 0 = unlimited).
/// </summary>
public sealed class BandwidthThrottle
{
    private long _bytesPerSecond;
    private double _tokens;
    private DateTimeOffset _lastRefill = DateTimeOffset.UtcNow;
    private readonly SemaphoreSlim _gate = new(1, 1);

    public BandwidthThrottle(long bytesPerSecond = 0)
    {
        _bytesPerSecond = Math.Max(0, bytesPerSecond);
        _tokens = _bytesPerSecond;
    }

    public void SetLimit(long bytesPerSecond)
    {
        _bytesPerSecond = Math.Max(0, bytesPerSecond);
    }

    public async Task ConsumeAsync(int bytes, CancellationToken ct)
    {
        var limit = Volatile.Read(ref _bytesPerSecond);
        if (limit <= 0 || bytes <= 0) return;

        await _gate.WaitAsync(ct);
        try
        {
            var now = DateTimeOffset.UtcNow;
            var elapsed = Math.Max(0, (now - _lastRefill).TotalSeconds);
            _tokens = Math.Min(limit, _tokens + elapsed * limit);
            _lastRefill = now;

            if (_tokens >= bytes)
            {
                _tokens -= bytes;
                return;
            }

            var deficit = bytes - _tokens;
            var waitSeconds = deficit / limit;
            _tokens = 0;
            if (waitSeconds > 0.005)
            {
                await Task.Delay(TimeSpan.FromSeconds(Math.Min(waitSeconds, 2.0)), ct);
            }
        }
        finally
        {
            _gate.Release();
        }
    }
}
