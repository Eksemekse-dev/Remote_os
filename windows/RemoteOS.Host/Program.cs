using System.Collections.Concurrent;
using System.Drawing;
using System.Drawing.Imaging;
using System.Net;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

const int Port = 8765;
var storePath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "RemoteOS", "trusted.json");
Directory.CreateDirectory(Path.GetDirectoryName(storePath)!);
var trusted = LoadTrusted(storePath);
var pending = new ConcurrentDictionary<string, TaskCompletionSource<bool>>();
var listener = new HttpListener();
listener.Prefixes.Add($"http://+:{Port}/");
try { listener.Start(); }
catch (HttpListenerException ex) { Console.Error.WriteLine($"Cannot listen on port {Port}: {ex.Message}"); return; }
Console.WriteLine($"RemoteOS host listening on port {Port}. Keep this window open; Ctrl+C stops it.");
Console.WriteLine("Pairing approval requests will appear here.");

while (listener.IsListening)
{
    HttpListenerContext ctx;
    try { ctx = await listener.GetContextAsync(); } catch { break; }
    _ = Task.Run(async () =>
    {
        try
        {
            if (ctx.Request.Url?.AbsolutePath == "/pair" && ctx.Request.HttpMethod == "POST")
            {
                var code = Convert.ToHexString(RandomNumberGenerator.GetBytes(3));
                var tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                pending[code] = tcs;
                Console.WriteLine($"Pair request from {ctx.Request.RemoteEndPoint}. Approve? Enter {code} within 60 seconds:");
                var approved = await Task.WhenAny(tcs.Task, Task.Delay(TimeSpan.FromSeconds(60))) == tcs.Task && tcs.Task.Result;
                pending.TryRemove(code, out _);
                if (!approved) { ctx.Response.StatusCode = 403; ctx.Response.Close(); return; }
                var key = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32));
                trusted[key] = DateTimeOffset.UtcNow;
                SaveTrusted(storePath, trusted);
                await Reply(ctx, JsonSerializer.Serialize(new { key, host = Environment.MachineName }));
                return;
            }
            if (ctx.Request.Url?.AbsolutePath == "/ws" && ctx.Request.IsWebSocketRequest)
            {
                var key = ctx.Request.Headers["X-RemoteOS-Key"];
                if (key is null || !trusted.ContainsKey(key)) { ctx.Response.StatusCode = 401; ctx.Response.Close(); return; }
                var socket = (await ctx.AcceptWebSocketAsync(null)).WebSocket;
                await ServeSocket(socket);
                return;
            }
            if (ctx.Request.Url?.AbsolutePath == "/approve" && ctx.Request.HttpMethod == "POST")
            {
                using var reader = new StreamReader(ctx.Request.InputStream);
                var code = (await reader.ReadToEndAsync()).Trim().ToUpperInvariant();
                if (pending.TryGetValue(code, out var request)) request.TrySetResult(true);
                await Reply(ctx, "{\"ok\":true}");
                return;
            }
            await Reply(ctx, "{\"service\":\"RemoteOS\",\"status\":\"ready\"}");
        }
        catch { try { ctx.Response.Abort(); } catch { } }
    });
}

Dictionary<string, DateTimeOffset> LoadTrusted(string path)
{
    try { return JsonSerializer.Deserialize<Dictionary<string, DateTimeOffset>>(File.ReadAllText(path)) ?? new(); }
    catch { return new(); }
}
void SaveTrusted(string path, Dictionary<string, DateTimeOffset> data) =>
    File.WriteAllText(path, JsonSerializer.Serialize(data));
async Task Reply(HttpListenerContext c, string body)
{
    var bytes = Encoding.UTF8.GetBytes(body);
    c.Response.ContentType = "application/json";
    c.Response.ContentLength64 = bytes.Length;
    await c.Response.OutputStream.WriteAsync(bytes);
    c.Response.Close();
}
async Task ServeSocket(WebSocket ws)
{
    var buffer = new byte[64 * 1024];
    while (ws.State == WebSocketState.Open)
    {
        // Send a JPEG desktop frame, then receive one control message.
        using var bitmap = new Bitmap(Screen.PrimaryScreen!.Bounds.Width, Screen.PrimaryScreen.Bounds.Height);
        using (var g = Graphics.FromImage(bitmap)) g.CopyFromScreen(0, 0, 0, 0, bitmap.Size);
        using var ms = new MemoryStream();
        bitmap.Save(ms, ImageFormat.Jpeg);
        var frame = ms.ToArray();
        await ws.SendAsync(frame, WebSocketMessageType.Binary, true, CancellationToken.None);
        if (ws.State != WebSocketState.Open) break;
        if (ws.CloseStatus.HasValue) break;
        if (ws.State == WebSocketState.Open && ws.ReceiveAsync(buffer, CancellationToken.None).IsCompletedSuccessfully)
        {
            var json = Encoding.UTF8.GetString(buffer, 0, buffer.Length);
            try { ApplyControl(JsonDocument.Parse(json).RootElement); } catch { }
        }
        await Task.Delay(100);
    }
    try { await ws.CloseAsync(WebSocketCloseStatus.NormalClosure, "bye", CancellationToken.None); } catch { }
}
void ApplyControl(JsonElement e)
{
    var type = e.TryGetProperty("type", out var t) ? t.GetString() : "";
    if (type == "move") SetCursorPos(e.GetProperty("x").GetInt32(), e.GetProperty("y").GetInt32());
    if (type == "click") { mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero); mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero); }
    if (type == "scroll") mouse_event(0x0800, 0, 0, e.GetProperty("delta").GetInt32(), UIntPtr.Zero);
    if (type == "text") SendKeys.SendWait(e.GetProperty("value").GetString() ?? "");
}
[DllImport("user32.dll")] static extern bool SetCursorPos(int X, int Y);
[DllImport("user32.dll")] static extern void mouse_event(uint flags, uint dx, uint dy, int data, UIntPtr extraInfo);
