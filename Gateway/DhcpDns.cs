using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// HomeLink's own Windows hotspot already supplies the address, gateway and lease.
// Supply one tunnel DNS address on each valid hotspot OFFER and ACK.
public sealed class HotspotDhcp : IDisposable
{
    const string Native = "WinDivert.dll";
    const string Filter = "outbound and !loopback and ip and udp and ip.SrcAddr == 192.168.137.1 " +
        "and udp.SrcPort == 67 and udp.DstPort == 68 and (ip.DstAddr == 255.255.255.255 " +
        "or (ip.DstAddr >= 192.168.137.2 and ip.DstAddr <= 192.168.137.255))";
    const uint Gateway = 0xC0A88901;
    const uint TunnelDns = 0xC613F602;
    const int Offer = 2, Ack = 5;

    [StructLayout(LayoutKind.Explicit, Size=80)]
    struct Address {
        [FieldOffset(16)] public uint IfIndex;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern IntPtr LoadLibraryEx(string file, IntPtr reserved, uint flags);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern uint GetModuleFileName(IntPtr module, StringBuilder path, int length);
    [DllImport(Native, ExactSpelling=true, SetLastError=true)]
    static extern IntPtr WinDivertOpen([MarshalAs(UnmanagedType.LPStr)]string filter, int layer, short priority, ulong flags);
    [DllImport(Native, ExactSpelling=true, SetLastError=true)]
    static extern bool WinDivertRecv(IntPtr handle, [Out] byte[] buffer, uint capacity, out uint size, out Address address);
    [DllImport(Native, ExactSpelling=true, SetLastError=true)]
    static extern bool WinDivertSend(IntPtr handle, byte[] buffer, uint size, out uint written, ref Address address);
    [DllImport(Native, ExactSpelling=true, SetLastError=true)]
    static extern bool WinDivertHelperCalcChecksums([In,Out] byte[] buffer, uint size, ref Address address, ulong flags);
    [DllImport(Native, ExactSpelling=true, SetLastError=true)]
    static extern bool WinDivertShutdown(IntPtr handle, int how);
    [DllImport(Native, ExactSpelling=true, SetLastError=true)]
    static extern bool WinDivertClose(IntPtr handle);

    static IntPtr module;
    readonly IntPtr handle;
    readonly Thread worker;
    readonly object nativeLock = new object();
    bool closed;
    volatile uint hotspot;
    volatile string failure;
    int disposed, offers, acks, skipped;
    int missed, missedOffers, missedAcks;
    public int Offers { get { return Volatile.Read(ref offers); } }
    public int Acks { get { return Volatile.Read(ref acks); } }
    public int Skipped { get { return Volatile.Read(ref skipped); } }
    public int Missed { get { return Volatile.Read(ref missed); } }
    public int MissedInRow {
        get { return Math.Max(Volatile.Read(ref missedOffers), Volatile.Read(ref missedAcks)); }
    }
    public string Failure { get { return failure; } }

    // Drain on the PowerShell worker, retaining only short summaries, not packets.
    readonly Queue<string> events = new Queue<string>();
    public string[] DrainEvents() {
        lock (events) {
            string[] lines = events.ToArray();
            events.Clear();
            return lines;
        }
    }

    void Record(string line) {
        lock (events) {
            if (events.Count >= 48) events.Dequeue();
            events.Enqueue(line);
        }
    }

    public HotspotDhcp(string directory) {
        // The worker verifies both files before this call. Keep one library
        // reference for this worker process, including successive radio sessions.
        string path = Path.GetFullPath(Path.Combine(directory, Native));
        if (module == IntPtr.Zero) {
            module = LoadLibraryEx(path, IntPtr.Zero, 0x900); // DLL directory and System32
            if (module == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        var loaded = new StringBuilder(1024);
        if (GetModuleFileName(module, loaded, loaded.Capacity) == 0 ||
            !String.Equals(loaded.ToString(), path, StringComparison.OrdinalIgnoreCase))
            throw new IOException("Unexpected WinDivert module path");
        handle = WinDivertOpen(Filter, 0, 0, 0);
        if (handle == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error());
        try {
            worker = new Thread(Run) { IsBackground=true, Name="HomeLink Hotspot DHCP" };
            worker.Start();
        } catch { WinDivertClose(handle); throw; }
    }

    public void Bind(uint index) {
        if (index == 0) throw new ArgumentException("Wi-Fi Direct interface index");
        hotspot = index;
    }

    static int Word(byte[] data, int pos) {
        return data[pos] * 256 + data[pos+1];
    }
    static uint IPv4(byte[] data, int pos) {
        return ((uint)Word(data,pos) << 16) | (uint)Word(data,pos+2);
    }
    static bool IsClient(uint ip) {
        return ip > Gateway && ip < 0xC0A889FF;
    }

    static void PutWord(byte[] data, int pos, int value) {
        data[pos] = (byte)(value >> 8);
        data[pos+1] = (byte)value;
    }

    // Leave the original datagram intact for pass-through on validation or
    // checksum failure. A valid DHCP reply can omit option 6 entirely.
    internal static byte[] SetDns(byte[] data, int length, out int type, out string detail) {
        type = 0;
        detail = "IPv4 长度、分片或来源异常";
        if (length < 20+8+240 || length > data.Length || data[0] >> 4 != 4 ||
            data[9] != 17 || Word(data,2) != length || (Word(data,6) & 0x3fff) != 0 ||
            IPv4(data,12) != Gateway) return null;
        uint destination = IPv4(data,16);
        detail = "目标不在热点网段";
        if (destination != uint.MaxValue && destination != 0xC0A889FF && !IsClient(destination)) return null;
        int udp = (data[0] & 15)*4;
        int boot = udp+8;
        detail = "UDP 长度或端口异常";
        if (udp < 20 || length < boot+240 || Word(data,udp) != 67 ||
            Word(data,udp+2) != 68 || Word(data,udp+4) != length-udp) return null;
        detail = "DHCP 回复头或中继字段异常";
        if (data[boot] != 2 || IPv4(data,boot+24) != 0 || IPv4(data,boot+236) != 0x63825363) return null;
        uint assigned = IPv4(data,boot+16);
        detail = "租约地址不在热点网段";
        if (!IsClient(assigned) && !(assigned == 0 && IsClient(IPv4(data,boot+12)))) return null;

        var dnsOptions = new List<int>();
        int slot = -1;
        int lastOption = boot+240;
        bool end = false;
        for (int pos=lastOption; pos < length; ) {
            int start = pos;
            int option = data[pos++];
            if (option == 0) continue;
            if (option == 255) { end=true; break; }
            detail = "选项长度越界";
            if (pos >= length) return null;
            int count = data[pos++];
            if (pos+count > length) return null;
            if (option == 53) {
                detail = "消息类型重复或长度异常";
                if (type != 0 || count != 1) return null;
                type = data[pos];
            } else if (option == 54) {
                detail = "服务器标识与热点网关不符";
                if (count != 4 || IPv4(data,pos) != Gateway) return null;
            } else if (option == 52) {
                detail = "存在 DHCP 选项重载";
                return null;
            } else if (option == 6) {
                detail = "DNS 选项长度异常";
                if (count % 4 != 0) return null;
                dnsOptions.Add(start);
                if (slot < 0 && count >= 4) slot = start;
            }
            pos += count;
            lastOption = pos;
        }
        detail = "缺少结束标记";
        if (!end) return null;
        detail = "消息类型 " + type + " 无需改写";
        if (type != Offer && type != Ack) return null;

        // Reuse an existing field or insert six bytes immediately before END.
        // Consume trailing padding first. Never grow past the DHCP minimum MTU.
        bool append = slot < 0;
        int size = length;
        if (append) {
            slot = lastOption;
            size = Math.Max(length,slot+7);
            if (size > length && size > 576) {
                detail = "缺少 DNS 且报文无安全扩展空间";
                return null;
            }
        }
        byte[] result = new byte[size];
        Buffer.BlockCopy(data,0,result,0,length);
        foreach (int offset in dnsOptions)
            Array.Clear(result,offset,2 + data[offset+1]); // DHCP PAD
        result[slot] = 6;
        result[slot+1] = 4;
        for (int i=0; i<4; i++) result[slot+2+i] = (byte)(TunnelDns >> (24-8*i));
        if (append) result[slot+6] = 255;
        PutWord(result,2,size);
        PutWord(result,udp+4,size-udp);
        detail = dnsOptions.Count == 0 ? "缺少选项 6，已补入 DNS" :
                 append ? "选项 6 为空，已补入 DNS" : "已统一选项 6 的 DNS";
        return result;
    }

    bool OnHotspot(uint outgoing) {
        // An auto-joining client may request a lease before WinRT returns.
        // During that interval, require the actual Wi-Fi Direct gateway address.
        uint bound = hotspot;
        if (bound != 0 && outgoing != 0) return bound == outgoing;
        foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces()) {
            if (adapter.OperationalStatus != OperationalStatus.Up ||
                adapter.Description.IndexOf("Wi-Fi Direct",StringComparison.OrdinalIgnoreCase) < 0) continue;
            var properties = adapter.GetIPProperties();
            var v4 = properties.GetIPv4Properties();
            if (v4 == null || (outgoing != 0 && outgoing != v4.Index) ||
                (bound != 0 && bound != v4.Index)) continue;
            foreach (var address in properties.UnicastAddresses)
                if (address.Address.ToString() == "192.168.137.1") return true;
        }
        return false;
    }

    void Run() {
        try {
            byte[] packet = new byte[65535];
            Address address;
            uint length;
            while (WinDivertRecv(handle, packet, (uint)packet.Length, out length, out address)) {
                int type;
                string detail;
                byte[] result = SetDns(packet,(int)length,out type,out detail);
                Address sendAddress = address;
                bool hotspotLease = false;
                if (type == Offer || type == Ack) {
                    try {
                        hotspotLease = OnHotspot(address.IfIndex);
                        if (!hotspotLease) {
                            detail = "热点接口未匹配，已绑定接口 " + hotspot;
                            result = null;
                        } else if (result != null && !WinDivertHelperCalcChecksums(result,(uint)result.Length,ref sendAddress,0)) {
                            detail = "重算校验和失败";
                            result = null;
                        }
                    } catch (NetworkInformationException ex) {
                        detail = "无法确认热点接口，错误码 " + ex.ErrorCode;
                        result = null;
                    }
                }
                bool changed = result != null;
                uint sendLength = changed ? (uint)result.Length : length;
                if (!changed) sendAddress = address;
                uint sent;
                if (!WinDivertSend(handle,result ?? packet,sendLength,out sent,ref sendAddress) || sent != sendLength)
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                // Non-lease traffic (including type 0) and other interfaces never
                // count as a failed lease. Successful offers cannot mask bad ACKs.
                if (!changed) {
                    Interlocked.Increment(ref skipped);
                    if (hotspotLease) {
                        Interlocked.Increment(ref missed);
                        if (type == Offer) Interlocked.Increment(ref missedOffers);
                        else Interlocked.Increment(ref missedAcks);
                    }
                } else {
                    Volatile.Write(ref missedOffers, 0);
                    if (type == Offer) Interlocked.Increment(ref offers);
                    else {
                        Volatile.Write(ref missedAcks, 0);
                        Interlocked.Increment(ref acks);
                    }
                }
                string kind = type == Offer ? "OFFER" : type == Ack ? "ACK" : "类型 " + type;
                Record("DHCP " + kind + " · 出接口 " + address.IfIndex + " · " +
                       (changed ? detail + " 198.19.246.2" : "原样转交 · " + detail) +
                       " · 字节 " + length + " → " + sendLength);
            }
            int code = Marshal.GetLastWin32Error();
            if (Volatile.Read(ref disposed) == 0) failure = "WinDivertRecv " + code;
        } catch (Exception ex) { failure = ex.Message; }
        finally {
            lock (nativeLock) {
                WinDivertClose(handle);
                closed = true;
            }
        }
    }

    public void Dispose() {
        if (Interlocked.Exchange(ref disposed,1) != 0) return;
        lock (nativeLock) {
            if (!closed) WinDivertShutdown(handle,1); // stop new replies and drain the queue
        }
        if (!worker.Join(2500)) throw new TimeoutException("DHCP worker shutdown");
    }
}
