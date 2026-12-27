using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading.Tasks;

// Obtain the core's synthetic destination without updating the Windows DNS cache.
public static class TunnelProbe
{
    // The gateway polls these bounded UDP requests without stopping its watchdog.
    public static Task<string> QueryAsync(string host, string server, int port)
    {
        return Task.Run(() => Query(host, server, port));
    }

    static void SkipName(byte[] message, ref int offset)
    {
        while (offset < message.Length)
        {
            int size = message[offset++];
            if (size == 0) return;
            if ((size & 192) == 192) { offset++; return; }
            if (size > 63) break;
            offset += size;
        }
        throw new IOException("DNS name");
    }

    // Send one UDP A question without using or populating the Windows DNS cache.
    public static string Query(string host, string server, int port)
    {
        byte[] id = Guid.NewGuid().ToByteArray();
        var packet = new MemoryStream();
        var header = new byte[] {id[0], id[1], 1,0, 0,1, 0,0, 0,0, 0,0};
        packet.Write(header,0,header.Length);
        foreach (string label in host.Split('.'))
        {
            byte[] part = Encoding.ASCII.GetBytes(label);
            if (part.Length == 0 || part.Length > 63) throw new ArgumentException("bad label");
            packet.WriteByte((byte)part.Length);
            packet.Write(part,0,part.Length);
        }
        packet.Write(new byte[]{0,0,1,0,1},0,5);
        byte[] question = packet.ToArray();
        using (var udp = new UdpClient(AddressFamily.InterNetwork))
        {
            udp.Client.ReceiveTimeout = 2200;
            udp.Connect(IPAddress.Parse(server),port);
            udp.Send(question,question.Length);
            IPEndPoint peer = null;
            byte[] reply = udp.Receive(ref peer);
            if (reply.Length < 12 || reply[0] != id[0] || reply[1] != id[1] ||
                (reply[2] & 128) == 0 || (reply[3] & 15) != 0 || reply[4] != 0 || reply[5] != 1)
                throw new IOException("DNS invalid response");
            int offset = 12;
            SkipName(reply,ref offset);
            offset += 4;
            for (int i = 0; i < 256 * reply[6] + reply[7]; i++)
            {
                SkipName(reply,ref offset);
                if (offset + 10 > reply.Length) break;
                int length = reply[offset+8]*256 + reply[offset+9];
                if (offset + 10 + length > reply.Length) break;
                if (reply[offset] == 0 && reply[offset+1] == 1 && reply[offset+2] == 0 &&
                    reply[offset+3] == 1 && length == 4)
                    return new IPAddress(reply.Skip(offset+10).Take(4).ToArray()).ToString();
                offset += 10 + length;
            }
            throw new IOException("DNS no A");
        }
    }
}
