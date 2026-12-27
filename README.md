# HomeLink for Windows

[简体中文](README.zh-CN.md)

HomeLink lets a Windows PC send selected traffic through a **Remote Exit** while an always-on PC shares that exit with phones and smart devices over 2.4 GHz Wi-Fi. The two PCs can share a single TCP port forward. Both sites can have changing public IP addresses.

| Role | Where it runs | What it does |
| --- | --- | --- |
| [Desktop Client](Desktop) | Your everyday PC | Routes a Chrome Incognito session, named processes or the whole desktop through the Remote Exit. |
| [Hotspot Gateway](Gateway) | An always-on PC with wired Ethernet and a spare Wi-Fi adapter | Runs the hotspot. Its own IPv4 route can be switched independently of the devices on Wi-Fi. |
| Remote Exit | A machine on the network whose public IP you want to use | Runs a compatible service you supply. The two Windows packages connect to it. |

**For a single PC**, start with Desktop Client and its own port forward. **For phones or smart devices**, use Hotspot Gateway. To use both at once with one forward, add the [LAN relay](#share-one-forward-between-both-pcs).

## What shaped this design

- **Same site, two routes.** A video page and its CDN requests can use the remote connection in Incognito while a regular window stays direct, even on the same domain. This avoids maintaining a list of media hosts. The scope covers every Incognito window in the selected Chrome profile. Regular cookies stay in the regular session, so sign in again in Incognito when needed.
- **One active forwarding session.** In the original setup, taking control from a second PC interrupted the first PC's UU Remote mapping. Keeping the mapping on the gateway lets both PCs use it without competing for that session.
- **Devices with no proxy settings.** A 2.4 GHz device needs only the Wi-Fi name and password. Some phones acquired a valid lease but received no DNS server from Windows connection sharing. The gateway can supply DHCP option 6 on that hotspot, including when the option was missing entirely.
- **Different behavior on failure.** The gateway host normally uses Ethernet. Hotspot devices must lose connectivity if the tunnel fails. Windows Filtering Platform (WFP) rules restrict forwarded IPv4 traffic to the verified tunnel and block forwarded IPv6. Desktop and gateway-host routing can return to direct access during recovery.
- **Unattended recovery.** The mapping may take longer to start than Windows. The gateway waits for it and checks the tunnel before enabling the hotspot. Desktop can start in the tray and retry its Incognito proxy at sign-in. Transient failures at an IP lookup site are checked separately from tunnel failures.

## Build both packages

Use **64-bit Windows PowerShell 5.1** on Windows 11 x64 with the .NET Framework C# compiler. From the repository root, run

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build.ps1
```

[Build.ps1](Build.ps1) downloads pinned versions of mihomo and the WebView2 SDK, checks SHA-256 hashes and compiles the launchers and helpers. For an offline build, place the two archives named in the script in `.cache` and append `-Offline`. Extract each ZIP into its own folder before starting it. The application controls are in Chinese.

| Output | Launch | Requirements |
| --- | --- | --- |
| `dist\HomeLink-Desktop.zip` | `HomeLink.exe` | Administrator rights for process and global TUN modes. Chrome for Incognito mode. WebView2 Runtime for the optional speed test. |
| `dist\HomeLink-Gateway.zip` | `HomeLink-WiFi.exe` | Administrator rights, one active wired IPv4 default route and a driver supporting Windows Mobile Hotspot at 2.4 GHz with per-session configuration. |

## Connect a Remote Exit

Supply a Shadowsocks endpoint on TCP `19876` using `aes-256-gcm`. Use a privately generated **64-character hexadecimal pairing code** as the password, in uppercase text. Both apps uppercase the input. The mapped transport uses UDP-over-TCP v2 for UDP traffic. The Remote Exit must support this for applications that need UDP.

Choose the route that fits your setup.

| Desktop control | Connection |
| --- | --- |
| `UU 端口映射` · Local mapping | On the desktop, forward local TCP `127.0.0.1:29876` to `127.0.0.1:19876` on the Remote Exit. The endpoint can listen on remote loopback. |
| `热点网关中转` · Gateway relay | Put the same mapping on the gateway. Enter its private LAN IPv4 address on the desktop. The LAN bridge uses TCP `39876`. |
| `Tailscale` | Join both machines to the same tailnet. Enter the exit's Tailscale IPv4 address and make the service reachable there on port `19876`. This route uses native UDP. |

The hotspot always uses **local TCP 29876 on the gateway**. A loopback mapping needs no public router port. The forwarding software and Remote Exit service are managed separately.

### Desktop Client

1. Choose the route, enter the pairing code and click `测试出口` to compare the direct and remote public IPv4 addresses. HomeLink expects them to differ. The optional USTC IPv4 test reports throughput and latency for that route.
2. For a specific app, enter its executable name and any helper processes that open network connections. Choose `指定进程`. For system-wide routing choose `全局`. Private networks and control paths such as UU Remote, Tailscale and Remote Desktop have direct exceptions.
3. For browser-only use, choose `Chrome 无痕`. In `chrome://extensions`, enable Developer mode, load the unpacked [HomeLink-Chrome](Desktop/HomeLink-Chrome) folder and allow the extension in Incognito. Use the extension's toolbar button to open the exit check or a video page. The local SOCKS5 endpoint is `127.0.0.1:29877`.
4. Close all Incognito windows or switch off the extension proxy before disconnecting. The sign-in option prepares the local proxy for a gateway or local mapping. Opening a proxied window remains a toolbar action. Use `关闭` to stop manual routing or retries.

### Hotspot Gateway

1. Enable Wi-Fi and close any other Windows mobile hotspot. Reserve `192.168.137.0/24` for connection sharing and `198.19.246.0/24` for tunnel DNS. Start the mapping on the gateway.
2. Run `HomeLink-WiFi.exe`, choose an SSID and password and enter the pairing code. Keep `本地直连` for direct host traffic or select `远端全局（IPv4）` for remote host IPv4. Both modes use the remote path for hotspot clients.
3. Leave automatic DNS checked for devices that require it. The first setup downloads and verifies WinDivert. For offline setup, put `WinDivert-2.2.2-A.zip` beside the launcher. The gateway adjusts only matching DHCP replies for its hotspot. The router is `192.168.137.1` and the DNS server is `198.19.246.2`.
4. Click `保存并启动`. Boot, sign-in and tray tasks handle startup and recovery. Windows or the forwarding app may require a signed-in session. Minimizing or closing the panel keeps the worker running. `停用` keeps the settings for later. `移除后台` removes the tasks and stored settings.

### Share one forward between both PCs

The hotspot worker uses the mapping locally. To also serve Desktop Client, run a **SharedUU v2** relay on the gateway. It accepts a connection from the allowed desktop, connects to local TCP `29876`, sends the five ASCII bytes `HLUU2` to the desktop and then copies the encrypted stream in both directions. A plain TCP port proxy lacks this handshake.

For a foreground relay, copy `HomeLink-Relay.dll` from the built Desktop ZIP to the gateway. Run this from its directory in Windows PowerShell. Use the gateway's Ethernet address and allow only the desktop's LAN address. Scope any inbound firewall permission for TCP `39876` to that desktop.

```powershell
Add-Type -Path .\HomeLink-Relay.dll
$gatewayIP = Read-Host 'Gateway Ethernet IPv4'
$desktopIP = Read-Host 'Allowed desktop LAN IPv4'
$relay = [HomeLinkBridge]::new($gatewayIP, 39876, $desktopIP, '127.0.0.1', 29876, $true)
try {
    $listener = $relay.Start()
    Read-Host 'Press Enter to stop the LAN relay'
} finally {
    $relay.Dispose()
}
```

This example runs until you press Enter. For unattended sharing, use a separately managed compatible relay. The hotspot itself works independently of this relay.

## Check the result

| Check | Expected result |
| --- | --- |
| Open the same IP check in regular Chrome and via the extension, with desktop Incognito mode selected | The regular browser uses the local exit. Incognito shows the remote address. |
| Put a phone in airplane mode, turn Wi-Fi back on and join the hotspot with automatic DNS | With automatic DNS enabled, the phone receives `198.19.246.2` and shows the remote public IPv4. Rejoin to renew an old lease. |
| Pause the mapping with the gateway host set to direct | The phone loses internet access or disconnects. The gateway host stays online over Ethernet. Restore the mapping and verify the remote IP again. |
| Review `日志` after a device joins | A DHCP ACK shows a lease response. Check actual web access and tunnel traffic separately. A blocked packet counter alone cannot diagnose an outage. |

## Local data and dependencies

Desktop stores per-user settings under `%LOCALAPPDATA%\HomeLinkDesktop`. Gateway uses `%ProgramFiles%\HomeLinkGateway`. Windows DPAPI protects saved secrets. A fresh gateway panel launch starts a new log. Review diagnostics for IP addresses and network details before sharing.

Exit and health checks may contact `4.ipw.cn`, `api4.ipify.org`, `ipv4.icanhazip.com`, `www.baidu.com` and `www.qq.com`. The speed test uses `test.ustc.edu.cn`. See the [desktop](Desktop/ClientConfig.ps1) and [gateway](Gateway/Tunnel.ps1) configurations for DNS providers. Dependency versions, license information and upstream source links are in [ThirdParty.txt](build/ThirdParty.txt).
