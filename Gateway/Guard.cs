using System;
using System.ComponentModel;
using System.Net;
using System.Runtime.InteropServices;

// Windows x64, fwpmu.h / fwpmtypes.h. No kernel driver or firewall service restart.
// A persistent subnet deny survives loss of the supervisor. Interface-index rules
// live only until BFE stops. Only the supervisor's dynamic session can permit
// traffic to the live TUN, and only within this product's private sublayer.
public sealed class HotspotGuard : IDisposable
{
    const string Wfp = "fwpuclnt.dll";
    const uint Block = 0x1001, Permit = 0x1002, Missing = 0x80320003;
    const uint Persistent = 1, Dynamic = 1;
    const string Title = "HomeLink Hotspot Gateway";
    static readonly Guid Layer4 = new Guid("a82acc24-4ee1-4ee1-b465-fd1d25cb10a4");
    static readonly Guid Layer6 = new Guid("7b964818-19c7-493a-b71f-832c3684d28c");
    static readonly Guid Connect6 = new Guid("4a72393b-319f-44bc-84c3-ba54dcb3b6b4");
    static readonly Guid Source = new Guid("ae96897e-2e94-4bc9-b313-b27ee80e574d");
    static readonly Guid Destination = new Guid("2d79133b-b390-45c6-8699-acaceaafed33");
    static readonly Guid OutLuid = new Guid("1076b8a5-6323-4c5e-9810-e8d3fc9e6136");
    static readonly Guid NextHop = new Guid("f09bd5ce-5150-48be-b098-c25152fb1f92");
    static readonly Guid InIndex = new Guid("2311334d-c92d-45bf-9496-edf447820e2d");
    static readonly Guid OutIndex = new Guid("35cf6522-4139-45ee-a0d5-67b80949d879");
    static readonly Guid Remote = new Guid("b235ae9a-1d64-49b8-a44c-5ff3d9095045");
    static readonly Guid Group = Key(0);
    static Guid Key(int n) { return new Guid("887ac655-7dc3-46f6-9ef0-3bb9531125" + n.ToString("x2")); }

    [StructLayout(LayoutKind.Sequential)] struct Display {
        [MarshalAs(UnmanagedType.LPWStr)] public string Name;
        [MarshalAs(UnmanagedType.LPWStr)] public string Description;
    }
    [StructLayout(LayoutKind.Sequential)] struct Blob { public uint Size; public IntPtr Data; }
    [StructLayout(LayoutKind.Sequential)] struct Session {
        public Guid Key; public Display Label; public uint Flags, Timeout, ProcessId;
        public IntPtr Sid, User; public int Kernel;
    }
    [StructLayout(LayoutKind.Sequential)] struct Sublayer {
        public Guid Key; public Display Label; public uint Flags; public IntPtr Provider;
        public Blob Data; public ushort Weight;
    }
    [StructLayout(LayoutKind.Sequential)] struct Value {
        public uint Type; public IntPtr Data;
    }
    [StructLayout(LayoutKind.Sequential)] struct Condition {
        public Guid Field; public uint Match; public Value Value;
    }
    [StructLayout(LayoutKind.Sequential)] struct ActionData { public uint Type; public Guid Callout; }
    [StructLayout(LayoutKind.Sequential)] struct Filter {
        public Guid Key; public Display Label; public uint Flags; public IntPtr Provider;
        public Blob Data; public Guid Layer, Group; public Value Weight;
        public uint Count; public IntPtr Conditions; public ActionData Action;
        public ulong ContextLo, ContextHi; public IntPtr Reserved; public ulong Id; public Value Effective;
    }
    [DllImport(Wfp)] static extern uint FwpmEngineOpen0(IntPtr host, uint auth, IntPtr identity, ref Session session, out IntPtr engine);
    [DllImport(Wfp)] static extern uint FwpmEngineClose0(IntPtr engine);
    [DllImport(Wfp)] static extern uint FwpmTransactionBegin0(IntPtr engine, uint flags);
    [DllImport(Wfp)] static extern uint FwpmTransactionAbort0(IntPtr engine);
    [DllImport(Wfp)] static extern uint FwpmTransactionCommit0(IntPtr engine);
    [DllImport(Wfp)] static extern uint FwpmSubLayerAdd0(IntPtr engine, ref Sublayer sub, IntPtr security);
    [DllImport(Wfp)] static extern uint FwpmSubLayerDeleteByKey0(IntPtr engine, ref Guid id);
    [DllImport(Wfp)] static extern uint FwpmSubLayerGetByKey0(IntPtr engine, ref Guid id, out IntPtr sub);
    [DllImport(Wfp)] static extern uint FwpmFilterAdd0(IntPtr engine, ref Filter filter, IntPtr security, out ulong id);
    [DllImport(Wfp)] static extern uint FwpmFilterDeleteByKey0(IntPtr engine, ref Guid id);
    [DllImport(Wfp)] static extern uint FwpmFilterGetByKey0(IntPtr engine, ref Guid id, out IntPtr filter);
    [DllImport(Wfp)] static extern void FwpmFreeMemory0(ref IntPtr pointer);
    [DllImport(Wfp)] static extern uint FwpmNetEventCreateEnumHandle0(IntPtr engine, ref EventWindow range, out IntPtr handle);
    [DllImport(Wfp)] static extern uint FwpmNetEventEnum0(IntPtr engine, IntPtr handle, uint limit, out IntPtr events, out uint count);
    [DllImport(Wfp)] static extern uint FwpmNetEventDestroyEnumHandle0(IntPtr engine, IntPtr handle);
    [DllImport("iphlpapi.dll")] static extern uint ConvertInterfaceIndexToLuid(uint index, out ulong luid);

    [StructLayout(LayoutKind.Sequential)] struct EventWindow {
        public long Start, End;
        public uint Count;
        public IntPtr Conditions;
    }
    // FWPM_NET_EVENT0 on x64. Ignore endpoint addresses, AppId and user metadata.
    [StructLayout(LayoutKind.Explicit,Size=104)] struct NetEvent {
        [FieldOffset(88)] public uint Type;
        [FieldOffset(96)] public IntPtr Details;
    }

    IntPtr policy, lease, setup, publicV6;
    uint ap, tunnel, ethernet;
    ulong tunnelId, wiredId, apId;

    public static void ValidateLayout() {
        if (IntPtr.Size != 8 || Marshal.SizeOf(typeof(Filter)) != 200 ||
            Marshal.SizeOf(typeof(Session)) != 72 || Marshal.SizeOf(typeof(Condition)) != 40 ||
            Marshal.SizeOf(typeof(Sublayer)) != 72 || Marshal.OffsetOf(typeof(Filter),"Action").ToInt32()!=128)
            throw new PlatformNotSupportedException("WFP requires Windows x64");
    }
    static void Check(uint error, string operation) {
        if (error != 0) throw new InvalidOperationException("WFP " + operation + " 0x" + error.ToString("X8"));
    }
    static ulong Luid(uint index) {
        ulong id;
        Check(ConvertInterfaceIndexToLuid(index, out id),"adapter");
        if (id == 0 || index == 0) throw new InvalidOperationException("Invalid network interface");
        return id;
    }
    static IntPtr Open(bool temporary) {
        ValidateLayout();
        Session session = new Session { Flags=temporary ? Dynamic : 0, Timeout=5000 };
        session.Label.Name = Title;
        IntPtr engine;
        Check(FwpmEngineOpen0(IntPtr.Zero,10,IntPtr.Zero,ref session,out engine),"open");
        return engine;
    }
    static void Close(ref IntPtr engine) {
        if (engine == IntPtr.Zero) return;
        Check(FwpmEngineClose0(engine),"close");
        engine=IntPtr.Zero;
    }
    static void Transaction(IntPtr engine, Action changes) {
        Check(FwpmTransactionBegin0(engine,0),"begin");
        try { changes(); Check(FwpmTransactionCommit0(engine),"commit"); }
        catch { FwpmTransactionAbort0(engine); throw; }
    }
    bool HasGroup() {
        Guid key=Group;
        IntPtr ptr;
        uint rc=FwpmSubLayerGetByKey0(policy,ref key,out ptr);
        if (rc==0x80320007) return false;
        Check(rc,"get sublayer");
        try {
            Sublayer found=(Sublayer)Marshal.PtrToStructure(ptr,typeof(Sublayer));
            if (found.Label.Name != Title) throw new InvalidOperationException("WFP sublayer conflict");
            return true;
        } finally { FwpmFreeMemory0(ref ptr); }
    }
    static ulong FilterId(IntPtr engine, int number) {
        Guid key=Key(number);
        IntPtr ptr;
        uint rc=FwpmFilterGetByKey0(engine,ref key,out ptr);
        if (rc==Missing) return 0;
        Check(rc,"get filter");
        try {
            Filter found=(Filter)Marshal.PtrToStructure(ptr,typeof(Filter));
            if (found.Group!=Group || found.Action.Type != FilterAction(number))
                throw new InvalidOperationException("WFP filter conflict");
            return found.Id;
        } finally { FwpmFreeMemory0(ref ptr); }
    }
    static bool Present(IntPtr engine, int number) {
        return FilterId(engine,number)!=0;
    }
    void Delete(int number) {
        if (!Present(policy,number)) return;
        Guid key=Key(number);
        Check(FwpmFilterDeleteByKey0(policy,ref key),"remove "+number);
    }
    static Condition Index(uint index) {
        return new Condition {Field=InIndex,Value=new Value {Type=3,Data=(IntPtr)(long)index}};
    }
    static uint FilterAction(int number) {
        return number==4 || number==9 || number==10 || number==11 ? Permit : Block;
    }
    static int Weight(int number) {
        if(number==12 || number==13 || number==8 || number==14) return 15;
        return FilterAction(number)==Permit ? 14 : 2;
    }
    static Condition Pointer(Guid field, uint type, byte[] bytes) {
        IntPtr ptr=Marshal.AllocHGlobal(bytes.Length);
        Marshal.Copy(bytes,0,ptr,bytes.Length);
        return new Condition {Field=field,Value=new Value {Type=type,Data=ptr}};
    }
    static Condition Subnet(Guid field) {
        // FWP_V4_ADDR_AND_MASK uses host-order UINT32s: 192.168.137.0/24.
        return Pointer(field,256,new byte[]{0,137,168,192,0,255,255,255});
    }
    static Condition Prefix(string address, byte bits) {
        byte[] bytes=new byte[17];
        IPAddress.Parse(address).GetAddressBytes().CopyTo(bytes,0);
        bytes[16]=bits;
        return Pointer(Remote,257,bytes);
    }
    static void Add(IntPtr engine, int number, Guid layer, string description, params Condition[] conditions) {
        int size=Marshal.SizeOf(typeof(Condition));
        IntPtr data=Marshal.AllocHGlobal(size*conditions.Length);
        try {
            for(int i=0;i<conditions.Length;i++) Marshal.StructureToPtr(conditions[i],data+i*size,false);
            Filter filter=new Filter {Key=Key(number), Group=Group, Layer=layer,
                Count=(uint)conditions.Length,Conditions=data,Flags=number==1 ? Persistent : 0};
            filter.Label.Name=Title+" - "+description;
            filter.Action.Type=FilterAction(number);
            // A positive wired next hop wins even if another field says TUN.
            filter.Weight=new Value {Type=1,Data=(IntPtr)Weight(number)};
            ulong id;
            Check(FwpmFilterAdd0(engine,ref filter,IntPtr.Zero,out id),"add "+description);
        } finally {
            foreach(Condition c in conditions) if(c.Value.Type!=3) Marshal.FreeHGlobal(c.Value.Data);
            Marshal.FreeHGlobal(data);
        }
    }
    public HotspotGuard() { policy=Open(false); }
    public void LockSubnet() {
        Seal();
        Transaction(policy,delegate {
            if(!HasGroup()) {
                // Evaluate after higher-priority Windows sharing callouts.
                Sublayer sub=new Sublayer {Key=Group,Flags=Persistent,Weight=0};
                sub.Label.Name=Title;
                Check(FwpmSubLayerAdd0(policy,ref sub,IntPtr.Zero),"create sublayer");
            }
            if(!Present(policy,1)) Add(policy,1,Layer4,"deny hotspot subnet",Subnet(Source));
        });
    }
    // Cover the interval before Windows assigns the hotspot's interface index,
    // including an unexpected ICS subnet. Local traffic does not use IPFORWARD.
    public void BeforeRadio(uint wired, uint tun) {
        if(wired==tun || tun==0 || wired==0) throw new ArgumentException("Wrong uplink");
        LockSubnet();
        if(setup!=IntPtr.Zero) throw new InvalidOperationException("Setup already active");
        ethernet=wired;
        wiredId=Luid(wired);
        tunnel=tun;
        tunnelId=Luid(tun);
        setup=Open(true);
        byte[] uplink = BitConverter.GetBytes(wiredId);
        Transaction(setup,delegate {
            Add(setup,5,Layer6,"IPv6 startup",Pointer(OutLuid,4,uplink));
            Add(setup,8,Layer4,"IPv4 startup",Pointer(OutLuid,4,uplink));
            Add(setup,14,Layer4,"IPv4 startup next hop",Pointer(NextHop,4,uplink));
        });
        // Only the pre-verified TUN may carry traffic from the first association.
        // Keep the startup restrictions until the Wi-Fi Direct identity is known.
        OpenTunnelLease();
    }
    public void Bind(uint hotspot, uint tun) {
        if(hotspot==0 || hotspot==tun || hotspot==ethernet || tun!=tunnel ||
            tunnelId!=Luid(tun) || lease==IntPtr.Zero) throw new ArgumentException("Wrong hotspot adapter");
        ap=hotspot;
        apId=Luid(ap);
        Transaction(policy,delegate {
            Delete(2); Delete(3); Delete(12); Delete(13);
            Add(policy,2,Layer4,"deny other IPv4 forwarding",Index(ap));
            Add(policy,3,Layer6,"deny IPv6 forwarding",Index(ap));
            Add(policy,12,Layer4,"deny wired next hop by ingress",Index(ap),
                Pointer(NextHop,4,BitConverter.GetBytes(wiredId)));
            Add(policy,13,Layer4,"deny wired next hop by subnet",Subnet(Source),
                Pointer(NextHop,4,BitConverter.GetBytes(wiredId)));
        });
        AddReturnPath();
        Close(ref setup);
        Verify();
    }
    void OpenTunnelLease() {
        if(lease!=IntPtr.Zero || tunnelId!=Luid(tunnel)) throw new InvalidOperationException("Invalid TUN lease");
        lease=Open(true);
        try {
            // The ingress index and source subnet are independent deny rules.
            // An egress-only exception in this private sublayer covers both.
            Transaction(lease,delegate {
                Add(lease,4,Layer4,"Remote egress LUID",
                    Pointer(OutLuid,4,BitConverter.GetBytes(tunnelId)));
                // Only use the index as a fallback when the LUID is zero.
                Add(lease,9,Layer4,"Remote egress index with empty LUID",
                    Pointer(OutLuid,4,BitConverter.GetBytes(0UL)),
                    new Condition {Field=OutIndex,Value=new Value {Type=3,Data=(IntPtr)(long)tunnel}});
                Add(lease,10,Layer4,"Remote physical next hop",
                    Pointer(NextHop,4,BitConverter.GetBytes(tunnelId)));
            });
        } catch { Seal(); throw; }
    }
    void AddReturnPath() {
        // Replies can be classified again after ICS translates the destination.
        // This exception can only return packets to the private Wi-Fi segment.
        Add(lease,11,Layer4,"return to Wi-Fi clients",Subnet(Destination),
            Pointer(OutLuid,4,BitConverter.GetBytes(apId)));
    }
    public void AllowTunnel() {
        if(ap==0 || apId!=Luid(ap)) throw new InvalidOperationException("Invalid hotspot lease");
        OpenTunnelLease();
        try {
            AddReturnPath();
            Verify();
        } catch { Seal(); throw; }
    }
    public void Verify() {
        if (lease==IntPtr.Zero || Luid(tunnel)!=tunnelId || Luid(ap)!=apId ||
            Luid(ethernet)!=wiredId || !Present(policy,1) ||
            !Present(policy,2) || !Present(policy,3) || !Present(lease,4) || !Present(lease,9) ||
            !Present(lease,10) || !Present(lease,11) || !Present(policy,12) || !Present(policy,13) ||
            (publicV6!=IntPtr.Zero && (!Present(publicV6,6) || !Present(publicV6,7))))
            throw new InvalidOperationException("WFP protection unavailable");
    }
    public int[] CountDrops(DateTime startUtc) {
        // Query only the existing log, never enable/disable machine-wide tracing.
        // Count only drops attributed to this session's own IPv4 filters.
        int[] result=new int[3];
        ulong subnet=FilterId(policy,1), ingress=FilterId(policy,2);
        ulong wiredIn=FilterId(policy,12), wiredSubnet=FilterId(policy,13);
        if(subnet==0 || ingress==0 || wiredIn==0 || wiredSubnet==0)
            throw new InvalidOperationException("Missing forwarding guard");
        DateTime now=DateTime.UtcNow;
        if(startUtc>=now) return result;
        EventWindow range=new EventWindow {Start=startUtc.ToFileTimeUtc(),End=now.ToFileTimeUtc()};
        IntPtr query;
        Check(FwpmNetEventCreateEnumHandle0(policy,ref range,out query),"event query");
        try {
            for(int page=0;page<8;page++) {
                IntPtr events;
                uint count;
                Check(FwpmNetEventEnum0(policy,query,128,out events,out count),"event page");
                try {
                    for(int i=0;i<count;i++) {
                        IntPtr ptr=Marshal.ReadIntPtr(events,i*IntPtr.Size);
                        if(ptr==IntPtr.Zero) continue;
                        NetEvent e=(NetEvent)Marshal.PtrToStructure(ptr,typeof(NetEvent));
                        if(e.Type!=3 || e.Details==IntPtr.Zero) continue; // CLASSIFY_DROP
                        ulong id=(ulong)Marshal.ReadInt64(e.Details);
                        if(id==wiredIn || id==wiredSubnet) result[0]++;
                        else if(id==ingress) result[1]++;
                        else if(id==subnet) result[2]++;
                    }
                    if(count<128) break;
                } finally { if(events!=IntPtr.Zero) FwpmFreeMemory0(ref events); }
            }
        } finally { FwpmNetEventDestroyEnumHandle0(policy,query); }
        return result;
    }
    public void SetHostGlobal(bool enabled) {
        if(!enabled) { Close(ref publicV6); return; }
        if(publicV6!=IntPtr.Zero) return;
        publicV6=Open(true);
        try {
            Transaction(publicV6,delegate {
                Add(publicV6,6,Connect6,"host public IPv6",Prefix("2000::",3));
                Add(publicV6,7,Connect6,"host NAT64",Prefix("64:ff9b::",96));
            });
        } catch { Close(ref publicV6); throw; }
    }
    public void Seal() { Close(ref lease); }
    public void RadioStopped() {
        Seal(); Close(ref setup); Close(ref publicV6);
        Transaction(policy,delegate {
            if(!HasGroup()) return;
            Delete(12); Delete(13); Delete(2); Delete(3); Delete(1);
            Guid key=Group;
            Check(FwpmSubLayerDeleteByKey0(policy,ref key),"remove sublayer");
        });
    }
    public void Dispose() {
        Seal(); Close(ref publicV6); Close(ref setup); Close(ref policy);
    }
}
