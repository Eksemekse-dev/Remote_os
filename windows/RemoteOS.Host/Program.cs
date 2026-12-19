using System.Collections.Concurrent;
using System.Drawing;
using System.Drawing.Imaging;
using System.Net;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Windows.Forms;

const int Port = 8765;
var dataDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "RemoteOS");
Directory.CreateDirectory(dataDir);
var trustedPath = Path.Combine(dataDir, "trusted.json");
var pendingPath = Path.Combine(dataDir, "pending.txt");
var trusted = LoadTrusted(trustedPath);
var pending = new ConcurrentDictionary<string, TaskCompletionSource<bool>>();
var listener = new HttpListener();
listener.Prefixes.Add($"http://+:{Port}/");
listener.Start();

while (listener.IsListening)
{
    HttpListenerContext context;
    try { context = await listener.GetContextAsync(); }
    catch (HttpListenerException) { break; }

    _ = Handle(context);
}

async Task Handle(HttpListenerContext context)
{
    try
    {
        var path = context.Request.Url?.AbsolutePath ?? "/";
        if (path == "/pair" && context.Request.HttpMethod == "POST")
        {
            var code = Convert.ToHexString(RandomNumberGenerator.GetBytes(3));
            var approval = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            pending[code] = approval;
            await File.WriteAllTextAsync(pendingPath, code);
            var completed = await Task.WhenAny(approval.Task, Task.Delay(TimeSpan.FromMinutes(2)));
            pending.TryRemove(code, out _);
            try { File.Delete(pendingPath); } catch { }
            if (completed != approval.Task || !approval.Task.Result)
            {
                context.Response.StatusCode = 403;
                context.Response.Close();
                return;
            }

            var key = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32));
            trusted[key] = DateTimeOffset.UtcNow;
            SaveTrusted(trustedPath, trusted);
            await Reply(context, JsonSerializer.Serialize(new { key, host = Environment.MachineName }));
            return;
        }

        if (path == "/approve" && context.Request.HttpMethod == "POST")
        {
            if (context.Request.RemoteEndPoint?.Address is not { } address || !IPAddress.IsLoopback(address))
            {
                context.Response.StatusCode = 403;
                context.Response.Close();
                return;
            }
            using var reader = new StreamReader(context.Request.InputStream);
            var code = (await reader.ReadToEndAsync()).Trim().ToUpperInvariant();
            var ok = pending.TryGetValue(code, out var request) && request.TrySetResult(true);
            await Reply(context, JsonSerializer.Serialize(new { ok }));
            return;
        }

        if (path == "/ws" && context.Request.IsWebSocketRequest)
        {
            var key = context.Request.Headers["X-RemoteOS-Key"];
            if (key is null || !trusted.ContainsKey(key))
            {
                context.Response.StatusCode = 401;
                context.Response.Close();
                return;
            }
            var socket = (await context.AcceptWebSocketAsync(null)).WebSocket;
            await ServeSocket(socket);
            return;
        }

        await Reply(context, "{\"service\":\"RemoteOS\",\"status\":\"ready\"}");
    }
    catch
    {
        try { context.Response.Abort(); } catch { }
    }
}

async Task ServeSocket(WebSocket socket)
{
    var buffer = new byte[16 * 1024];
    while (socket.State == WebSocketState.Open)
    {
        try
        {
            using var bitmap = new Bitmap(Screen.PrimaryScreen!.Bounds.Width, Screen.PrimaryScreen.Bounds.Height);
            using (var graphics = Graphics.FromImage(bitmap))
                graphics.CopyFromScreen(0, 0, 0, 0, bitmap.Size);

            using var stream = new MemoryStream();
            bitmap.Save(stream, ImageFormat.Jpeg);
            await socket.SendAsync(stream.ToArray(), WebSocketMessageType.Binary, true, CancellationToken.None);

            var receive = await socket.ReceiveAsync(buffer, CancellationToken.None);
            if (receive.MessageType == WebSocketMessageType.Close) break;
            var json = Encoding.UTF8.GetString(buffer, 0, receive.Count);
            using var document = JsonDocument.Parse(json);
            ApplyControl(document.RootElement);
            await Task.Delay(60);
        }
        catch (WebSocketException) { break; }
        catch (JsonException) { }
        catch (Exception) { await Task.Delay(250); }
    }
    try { await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "closed", CancellationToken.None); } catch { }
}

void ApplyControl(JsonElement message)
{
    var type = message.TryGetProperty("type", out var value) ? value.GetString() : "";
    switch (type)
    {
        case "moveTo":
            Native.SetCursorPos(message.GetProperty("x").GetInt32(), message.GetProperty("y").GetInt32());
            break;
        case "moveBy":
            Native.GetCursorPos(out var point);
            Native.SetCursorPos(point.X + message.GetProperty("dx").GetInt32(),
                                point.Y + message.GetProperty("dy").GetInt32());
            break;
        case "click":
            Native.MouseEvent(0x0002, 0, 0, 0, UIntPtr.Zero);
            Native.MouseEvent(0x0004, 0, 0, 0, UIntPtr.Zero);
            break;
        case "rightClick":
            Native.MouseEvent(0x0008, 0, 0, 0, UIntPtr.Zero);
            Native.MouseEvent(0x0010, 0, 0, 0, UIntPtr.Zero);
            break;
        case "scroll":
            Native.MouseEvent(0x0800, 0, 0, message.GetProperty("delta").GetInt32(), UIntPtr.Zero);
            break;
        case "text":
            SendKeys.SendWait((message.GetProperty("value").GetString() ?? "").Replace("+", "{+}").Replace("%", "{%}").Replace("^", "{^}").Replace("~", "{~}"));
            break;
    }
}

Dictionary<string, DateTimeOffset> LoadTrusted(string path)
{
    try { return JsonSerializer.Deserialize<Dictionary<string, DateTimeOffset>>(File.ReadAllText(path)) ?? new(); }
    catch { return new(); }
}
void SaveTrusted(string path, Dictionary<string, DateTimeOffset> devices) =>
    File.WriteAllText(path, JsonSerializer.Serialize(devices));

async Task Reply(HttpListenerContext context, string body)
{
    var bytes = Encoding.UTF8.GetBytes(body);
    context.Response.ContentType = "application/json";
    context.Response.ContentLength64 = bytes.Length;
    await context.Response.OutputStream.WriteAsync(bytes);
    context.Response.Close();
}

static class Native
{
    [StructLayout(LayoutKind.Sequential)]
    internal struct POINT { public int X; public int Y; }
    [DllImport("user32.dll")] internal static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] internal static extern bool GetCursorPos(out POINT point);
    [DllImport("user32.dll", EntryPoint = "mouse_event")] internal static extern void MouseEvent(uint flags, uint dx, uint dy, int data, UIntPtr extraInfo);
}
