using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

// Windows 11. Keep the network core tied to the panel process, even on a crash.
public static class HomeLinkCoreGuard
{
    [StructLayout(LayoutKind.Sequential)]
    struct BasicLimits
    {
        public long ProcessTime, JobTime;
        public uint Flags;
        public UIntPtr MinWorkingSet, MaxWorkingSet;
        public uint MaxProcesses;
        public UIntPtr Affinity;
        public uint Priority, Scheduling;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedLimits
    {
        public BasicLimits Basic;
        public ulong Reads, Writes, Other, ReadBytes, WrittenBytes, OtherBytes;
        public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern SafeFileHandle CreateJobObject(IntPtr attributes, string name);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(SafeFileHandle job, int infoClass,
        ref ExtendedLimits limits, int size);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AssignProcessToJobObject(SafeFileHandle job, IntPtr process);

    public static SafeFileHandle Attach(Process core)
    {
        var job = CreateJobObject(IntPtr.Zero, null);
        if (job.IsInvalid) throw new Win32Exception();
        var limits = new ExtendedLimits();
        limits.Basic.Flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if (!SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf(limits)) ||
            !AssignProcessToJobObject(job, core.Handle))
        {
            int error = Marshal.GetLastWin32Error();
            job.Dispose();
            throw new Win32Exception(error);
        }
        return job;
    }

    [DllImport("iphlpapi.dll")]
    static extern uint GetExtendedTcpTable([Out] byte[] table, ref int size, bool sort,
        int family, int tableClass, int reserved);

    // Read the IPv4 listener table only. Match by PID and exact loopback binding.
    public static bool OwnsListener(int pid, int port)
    {
        const int AF_INET = 2, TCP_TABLE_OWNER_PID_LISTENER = 3;
        int size = 4096;
        for (int attempt = 0; attempt < 4; attempt++)
        {
            byte[] table = new byte[size];
            uint result = GetExtendedTcpTable(table, ref size, false, AF_INET,
                TCP_TABLE_OWNER_PID_LISTENER, 0);
            if (result == 122) continue; // ERROR_INSUFFICIENT_BUFFER
            if (result != 0) throw new Win32Exception((int)result);
            return Matches(table, pid, port);
        }
        return false;
    }

    static bool Matches(byte[] table, int pid, int port)
    {
        int count = BitConverter.ToInt32(table, 0);
        bool found = false;
        // MIB_TCPROW_OWNER_PID: state, local IPv4, local port, peer IPv4, peer port, PID.
        for (int row = 0, offset = 4; row < count; row++, offset += 24)
        {
            int localPort = (table[offset + 8] << 8) | table[offset + 9];
            if (localPort != port) continue;
            var address = new IPAddress(BitConverter.ToUInt32(table, offset + 4));
            if (address.Equals(IPAddress.Any)) return false;
            if (!address.Equals(IPAddress.Loopback)) continue;
            if (BitConverter.ToInt32(table, offset + 20) != pid) return false;
            found = true;
        }
        return found;
    }
}
