using System.Collections.Concurrent;
using System.Globalization;
using System.Runtime.InteropServices;

namespace OpenListDrive.App.Views;

// The UI owns the host HWND. One worker owns the mpv handle for its entire lifetime.
// Neither shutdown nor a blocked network read can block the XAML dispatcher.
internal sealed class EmbeddedMpv : IDisposable
{
    internal sealed record Snapshot(bool Loaded, double Position, double Duration, bool Paused,
        bool Buffering, bool Ended, long Heartbeat, string? Failure);
    private volatile Snapshot _state = new(false, 0, 0, false, false, false, Environment.TickCount64, null);
    internal Snapshot State => _state;
    private readonly ConcurrentQueue<string[]> _commands = new();
    private readonly nint _surface;
    private volatile bool _stop;
    private double _seek = -1;
    private long _seekChanged;
    private (int x,int y,int w,int h,bool show) _layout;

    internal EmbeddedMpv(nint parent, Uri uri, double position, double volume, IReadOnlyList<Uri> subtitles)
    {
        // WS_CHILD | WS_CLIPCHILDREN | WS_DISABLED: keep keyboard focus in WinUI.
        _surface = CreateWindowExW(0, "STATIC", "", 0x4A000000, 0, 0, 8, 8, parent, 0, 0, 0);
        if (_surface == 0) throw new InvalidOperationException("无法创建视频窗口");
        _ = Task.Run(() => Run(uri, position, volume, subtitles));
    }

    internal void Arrange(int x, int y, int width, int height, bool show)
    {
        var layout = (x,y,width,height,show);
        if (_stop || layout == _layout) return;
        _layout = layout;
        SetWindowPos(_surface, 0, x, y, Math.Max(1,width), Math.Max(1,height),
            0x0010u | (show ? 0x0040u : 0x0080u));
    }

    internal void Command(params string[] argv) => _commands.Enqueue(argv);
    internal void Seek(double seconds)
    {
        if (!double.IsFinite(seconds)) return;
        Interlocked.Exchange(ref _seekChanged, Environment.TickCount64);
        Interlocked.Exchange(ref _seek, Math.Max(0,seconds));
    }

    private static string Number(double value) => value.ToString("0.###", CultureInfo.InvariantCulture);

    private void Run(Uri uri, double start, double volume, IReadOnlyList<Uri> subtitles)
    {
        nint mpv = 0;
        try
        {
            if (_stop) return;
            mpv = mpv_create();
            if (mpv == 0) throw new InvalidOperationException("libmpv 初始化失败");
            void Option(string key, string value)
            {
                if (mpv_set_option_string(mpv,key,value) < 0)
                    throw new InvalidOperationException("不支持的播放选项 " + key);
            }
            Option("config","no");
            Option("load-scripts","no");
            Option("input-default-bindings","no");
            Option("input-vo-keyboard","no");
            Option("osc","no");
            Option("osd-level","0");
            Option("wid", _surface.ToInt64().ToString(CultureInfo.InvariantCulture));
            Option("keep-open","yes");
            Option("hwdec","auto-safe");
            Option("network-timeout","24");
            Option("volume", Number(volume));
            if (start>0) Option("start", Number(start));
            if (_stop) return;
            if (mpv_initialize(mpv)<0) throw new InvalidOperationException("播放引擎启动失败");
            Send(mpv,"loadfile",uri.AbsoluteUri,"replace");
            bool loaded=false;
            long nextSample=0;
            while (!_stop)
            {
                var ptr=mpv_wait_event(mpv,0.025);
                var ev=Marshal.PtrToStructure<Event>(ptr);
                if (ev.Id==1) throw new InvalidOperationException("播放引擎已退出");
                if (ev.Id==7 && ev.Data!=0 && Marshal.ReadInt32(ev.Data)==4)
                    throw new InvalidOperationException("视频流无法读取");
                if (ev.Id==8)
                {
                    loaded=true;
                    foreach (var sub in subtitles) Send(mpv,"sub-add",sub.AbsoluteUri,"auto");
                }
                while (_commands.TryDequeue(out var cmd)) Send(mpv,cmd);
                long now=Environment.TickCount64;
                if (loaded && now-Interlocked.Read(ref _seekChanged)>=95)
                {
                    double target=Interlocked.Exchange(ref _seek,-1);
                    if (target>=0) Send(mpv,"seek",Number(target),"absolute+exact");
                }
                if (now<nextSample) continue;
                nextSample=now+120;
                var prev=_state;
                _state=new Snapshot(loaded,DoubleValue(mpv,"time-pos",prev.Position),
                    DoubleValue(mpv,"duration",prev.Duration),Flag(mpv,"pause"),
                    Flag(mpv,"seeking")||Flag(mpv,"paused-for-cache"),Flag(mpv,"eof-reached"),now,null);
            }
        }
        catch (Exception ex) { _state = _state with { Failure=ex.Message }; }
        finally { if (mpv!=0) mpv_terminate_destroy(mpv); }
    }

    private static double DoubleValue(nint mpv,string key,double fallback) =>
        mpv_get_double(mpv,key,5,out var value)>=0 && double.IsFinite(value) && value>=0 ? value : fallback;

    private static bool Flag(nint mpv,string key) => mpv_get_flag(mpv,key,3,out var value)>=0 && value!=0;

    private static void Send(nint mpv,params string[] args)
    {
        var argv=new nint[args.Length+1];
        try
        {
            for (int i=0;i<args.Length;i++) argv[i]=Marshal.StringToCoTaskMemUTF8(args[i]);
            if (mpv_command_async(mpv,0,argv)<0) throw new InvalidOperationException("播放指令提交失败");
        }
        finally { foreach(var p in argv) if(p!=0) Marshal.FreeCoTaskMem(p); }
    }

    public void Dispose()
    {
        if (_stop) return;
        _stop=true;
        DestroyWindow(_surface);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Event { public int Id, Error; public ulong Reply; public nint Data; }

    private const string Lib="libmpv-2.dll";
    [DllImport(Lib)] private static extern nint mpv_create();
    [DllImport(Lib)] private static extern int mpv_initialize(nint h);
    [DllImport(Lib)] private static extern int mpv_set_option_string(nint h,string key,string value);
    [DllImport(Lib)] private static extern int mpv_command_async(nint h,ulong id,[In] nint[] argv);
    [DllImport(Lib)] private static extern nint mpv_wait_event(nint h,double timeout);
    [DllImport(Lib, EntryPoint="mpv_get_property")] private static extern int mpv_get_double(nint h,string key,int fmt,out double value);
    [DllImport(Lib, EntryPoint="mpv_get_property")] private static extern int mpv_get_flag(nint h,string key,int fmt,out int value);
    [DllImport(Lib)] private static extern void mpv_terminate_destroy(nint h);
    [DllImport("user32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
    private static extern nint CreateWindowExW(uint ex,string cls,string name,uint style,int x,int y,int w,int h,nint parent,nint menu,nint module,nint param);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint hwnd,nint after,int x,int y,int w,int h,uint flags);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(nint hwnd);
}
