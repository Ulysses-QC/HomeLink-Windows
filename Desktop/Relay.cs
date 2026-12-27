using System;
using System.Net;
using System.Collections.Generic;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;

// One fixed TCP destination. The stream stays encrypted by HomeLink.
public sealed class HomeLinkBridge : IDisposable
{
    readonly TcpListener listener;
    readonly IPAddress allowed;
    readonly IPEndPoint destination;
    readonly bool isHub;
    readonly HashSet<TcpClient> clients = new HashSet<TcpClient>();
    // Only exchanged on the LAN leg, before forwarding the original stream.
    static readonly byte[] Ready = System.Text.Encoding.ASCII.GetBytes("HLUU2");
    int opened, active, failed;
    volatile bool stopping;

    public HomeLinkBridge(string bind, int port, string client, string target, int targetPort, bool isHub)
    {
        listener = new TcpListener(IPAddress.Parse(bind), port);
        listener.ExclusiveAddressUse = true;
        allowed = IPAddress.Parse(client);
        destination = new IPEndPoint(IPAddress.Parse(target), targetPort);
        this.isHub = isHub;
    }

    public int Active { get { return Volatile.Read(ref active); } }
    public int Opened { get { return Volatile.Read(ref opened); } }
    public int Failed { get { return Volatile.Read(ref failed); } }
    public int Port { get { return ((IPEndPoint)listener.LocalEndpoint).Port; } }

    public void CheckHub()
    {
        using (var probe = new TcpClient(AddressFamily.InterNetwork))
        {
            Connect(probe).GetAwaiter().GetResult();
        }
    }

    async Task Connect(TcpClient outgoing)
    {
        using (var timer = new CancellationTokenSource(5000))
        using (timer.Token.Register(outgoing.Close))
        {
            await outgoing.ConnectAsync(destination.Address, destination.Port).ConfigureAwait(false);
            if (isHub) return;
            var stream = outgoing.GetStream();
            var reply = new byte[Ready.Length];
            int offset = 0;
            while (offset < reply.Length)
            {
                int count = await stream.ReadAsync(reply, offset, reply.Length - offset).ConfigureAwait(false);
                if (count == 0) throw new System.IO.IOException("热点网关未确认 UU 本地连接，检查来源地址和端口映射。");
                for (int i = offset; i < offset + count; i++)
                    if (reply[i] != Ready[i]) throw new System.IO.IOException("请确认两台电脑都运行 SharedUU v2。");
                offset += count;
            }
        }
    }

    public Task Start()
    {
        listener.Start();
        return AcceptClients();
    }

    async Task AcceptClients()
    {
        try
        {
            while (!stopping)
            {
                TcpClient incoming = await listener.AcceptTcpClientAsync().ConfigureAwait(false);
                var peer = (IPEndPoint)incoming.Client.RemoteEndPoint;
                lock (clients)
                {
                    if (stopping || !peer.Address.Equals(allowed) || clients.Count >= 512)
                    {
                        incoming.Close();
                        continue;
                    }
                    clients.Add(incoming);
                }
                Serve(incoming);
            }
        }
        catch (ObjectDisposedException) { if (!stopping) throw; }
        catch (SocketException) { if (!stopping) throw; }
    }

    // Fire-and-forget per connection. Exceptions are contained here.
    async void Serve(TcpClient incoming)
    {
        Interlocked.Increment(ref active);
        bool connected = false;
        try
        {
            using (incoming)
            using (var outgoing = new TcpClient(AddressFamily.InterNetwork))
            {
                incoming.NoDelay = outgoing.NoDelay = true;
                await Connect(outgoing).ConfigureAwait(false);
                if (isHub)
                    await incoming.GetStream().WriteAsync(Ready, 0, Ready.Length).ConfigureAwait(false);
                connected = true;
                Interlocked.Increment(ref opened);
                await Task.WhenAll(Copy(incoming, outgoing), Copy(outgoing, incoming)).ConfigureAwait(false);
            }
        }
        catch (Exception)
        {
            if (!connected) Interlocked.Increment(ref failed);
        }
        finally
        {
            lock (clients) clients.Remove(incoming);
            Interlocked.Decrement(ref active);
        }
    }

    static async Task Copy(TcpClient from, TcpClient to)
    {
        try
        {
            await from.GetStream().CopyToAsync(to.GetStream(), 32768).ConfigureAwait(false);
            to.Client.Shutdown(SocketShutdown.Send);
        }
        catch (Exception)
        {
            from.Close();
            to.Close();
        }
    }

    public void Dispose()
    {
        stopping = true;
        listener.Stop();
        TcpClient[] open;
        lock (clients)
        {
            open = new TcpClient[clients.Count];
            clients.CopyTo(open);
        }
        foreach (TcpClient client in open) client.Close();
    }
}
