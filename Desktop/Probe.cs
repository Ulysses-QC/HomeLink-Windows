using System;
using System.Net;
using System.IO;

class HomeLinkProbe
{
    // A dedicated process makes the process rule test independent of the user's browsers.
    static int Main(string[] args)
    {
        if (args.Length != 1) return 2;
        Uri uri = new Uri(args[0]);
        if (uri.Scheme != Uri.UriSchemeHttps ||
            (uri.Host != "api4.ipify.org" && uri.Host != "4.ipw.cn" && uri.Host != "ipv4.icanhazip.com")) return 2;
        try {
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
            HttpWebRequest request = (HttpWebRequest)WebRequest.Create(uri);
            request.Proxy = null;
            request.Timeout = 8000;
            request.ReadWriteTimeout = 8000;
            request.AllowAutoRedirect = false;
            request.UserAgent = "HomeLink/1.0";
            using (WebResponse response = request.GetResponse())
            using (StreamReader reader = new StreamReader(response.GetResponseStream())) {
                IPAddress ip;
                if (!IPAddress.TryParse(reader.ReadLine().Trim(), out ip)) return 3;
                Console.WriteLine(ip);
            }
            return 0;
        }
        catch (Exception ex) {
            Console.Error.WriteLine(ex.Message);
            return 1;
        }
    }
}

