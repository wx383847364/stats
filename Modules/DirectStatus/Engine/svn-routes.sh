#!/bin/bash
# 直连路由维护脚本 v10.5
# 1) SVN / DNS 等固定 IP 直连
# 2) 多应用动态 IP 直连: 扫描目标进程实际远程连接 + 解析其域名,
#    对所有公网 IP 维护 host 路由, 服务器换 IP 自动跟随, 失效 IP 自动清理
#    应用匹配用 pgrep -f, 支持中文进程名(红果 · 个人版 等), lsof -c 对中文无效
# 3) 全局模式补漏: 保证 0.0.0.0/1 也指向隧道
# 4) [v10] 分域 DNS: 国内域名走国内 DNS, 境外域名走 /etc/resolver 指定的国外 DNS,
#    并从多台候选里实测"解析 + TLS 最快"的, 带迟滞避免来回切
# 5) [v7] 网段路由的"已存在"判断改用 canon() 归一化。
#    macOS netstat 对"等于默认类掩码"的前缀会省略 /len:
#      1-126 → /8,  128-191 → /16,  192-223 → /24
#    所以 139.159.0.0/16 显示成 "139.159" 而不是 "139.159/16",
#    旧版字符串比对永远对不上 -> 每分钟把这批网段删了重建一遍。
# 6) DNS 自愈: 加速器把 DNS 改成 8.8.8.8/1.1.1.1 时掰回国内
# 7) 支持外部配置 /usr/local/etc/directstatus.conf
# 8) [v9] 直连池: 见过的公网 IP 只增不减(7 天没再出现才剔除), 已直连的绝不动
# 9) [v9] 自动愈合: 发现应用挂在隧道(黄色感叹号) -> 立刻补直连路由;
#    老 socket 僵死(5 分钟零流量)才重启应用, 正在传数据的连接绝不断
# 10) [v9.9] 国外延迟探针 + DNS 预热(对齐 Windows 1.5.8):
#    探针每 5 分钟量一次首字节, 拆成 DNS / TLS 握手 / 等响应 三段写进
#    /var/run/directstatus-probe.state, 菜单里直接看"该动哪个旋钮";
#    预热每 2 分钟并发解析常用境外域名(喂 mDNSResponder), 把"首次访问要等
#    0.7-1.3 秒 DNS"提前省掉 —— 实测缓存命中只要 5-10 毫秒。
# 11) [v10.1] 应用延迟: 每个关注的 App 单独量 DNS 查询 / IP 往返 / TLS 握手,
#     写 /var/run/directstatus-app-latency.state，菜单"应用延迟"里列出。
#     同时修 utun 点对点隧道没有 gateway 行导致 TUN_UP 恒 0、探针从不运行的问题。
# 12) [v10.2] 国外 DNS 选型改为"按应用延迟实测排名": 把每个候选 DNS 用
#     ChatGPT 域名真查一遍 DNS 耗时, 再叠加 TLS 握手, 最低延迟的排第一并自动切换;
#     排名写 /var/run/directstatus-dns-rank.state, 菜单可直接看候选梯队。
# 13) [v10.3] 候选池扩到 23 个主流海外公共 DNS(Cloudflare/Google/Quad9/OpenDNS/
#     AdGuard/NextDNS/ControlD/DNS.SB/DNS0/Mullvad/Level3/FreeDNS/UncensoredDNS/
#     Freenom 等), 并行实测, 假地址自动淘汰; 菜单梯队显示前 10 名 + 失败汇总。
# 14) [v10.4] Apple 系统更新 CDN 加速直连: 给实测最快的联通 CDN 节点维护
#     物理网关 /32 直连路由(压过隧道 0/1、128.0/1), 并在 /etc/hosts 受管块里
#     把 updates.cdn-apple.com 锁定到首选节点, 防止开 VPN 后隧道 DNS 把它
#     解到海外或慢节点; 关闭开关时自动清除受管块。状态写菜单可读文件。
# 15) [v10.5] 菜单「立即刷新」= 真刷新环境: LaunchDaemon 用 WatchPaths 监听
#     REFRESH_FLAG, 菜单一 touch 立刻以 root 跑一轮本脚本(不用等 60 秒、不用密码)。
#     手动轮清 DNS 缓存并重选当前网关 DNS、清旧私网网关残留路由、补最新 conf 的
#     路由与 hosts、flush DNS 缓存; 对仍绑着隧道源连接的应用立即重连(含 root
#     后台服务如 ToDesk_Service), 带冷却防连点。结果写 refresh.state。
# 由 LaunchDaemon com.bruce.svn-routes 每 60 秒调用一次

# ---------- 开关 ----------
ENABLE_TUN_GLOBAL=1     # 1 = 自动补齐 0.0.0.0/1 到隧道的路由
ENABLE_SPLIT_DNS=1      # 1 = 分域 DNS: 境外域名走 /etc/resolver 单独指定的 DNS
ENFORCE_DNS=1           # 1 = 检测到公网 DNS(8.8.8.8 等) 时改回国内 DNS
# [v10] 国内走国内、国外走国外 —— 境外域名用 /etc/resolver 单独指定 DNS,
# 并从候选里实测"解析 + TLS 最快"的两台, 谁快用谁, 每 OVERSEAS_DNS_TTL 秒重测。
# 背景: 国内 DNS 对 chatgpt.com / api.openai.com 返回的是假地址(Facebook/Twitter 网段),
# 只靠 ENFORCE_DNS 把 DNS 掰回国内, 等于每 60 秒把 ChatGPT 弄坏一次。
ENABLE_OVERSEAS_DNS=1
# [v10.3] 候选池从 5 个扩到 23 个: 网上/GitHub 公共 DNS 清单(Public_DNS_Server /
# dnsperftest 等)里主流的非过滤(或可验证可用)解析器, 全部 anycast 且对 ChatGPT 无拦截:
#   Cloudflare 1.1.1.1 / 1.0.0.1          Google 8.8.8.8 / 8.8.4.4
#   Quad9 9.9.9.9 / 149.112.112.112       OpenDNS 208.67.222.222 / 208.67.220.220
#   AdGuard 非过滤 94.140.14.140          NextDNS 45.90.28.0 / 45.90.30.0
#   Control D 76.76.2.0 / 76.76.10.0      DNS.SB 185.222.222.222 / 45.11.45.11
#   DNS0.eu 193.110.81.0                  Mullvad 194.242.2.2 / 194.242.2.3
#   Level3 4.2.2.1 / 4.2.2.2              FreeDNS 37.235.1.174
#   UncensoredDNS 91.239.100.100          Freenom 80.80.80.80
# 引擎每次会并行实测全部候选(约 7 秒), 连不上/被污染(假地址)的自动淘汰, 不会拖慢选优;
# 想再加 DNS 直接往这里加 IP 即可(空格分隔), 每行一个也行。
# 实测备注(2026-12-21 本机): 1.1.1.1/1.0.0.1 在本地会被运营商直接劫持返回假地址,
# 探测会自动判 bad; 换成隧道出口更友好时它们可能重新可用, 所以仍留在候选池里。
OVERSEAS_DNS_CANDIDATES="
1.1.1.1 1.0.0.1
8.8.8.8 8.8.4.4
9.9.9.9 149.112.112.112
208.67.222.222 208.67.220.220
94.140.14.140
45.90.28.0 45.90.30.0
76.76.2.0 76.76.10.0
185.222.222.222 45.11.45.11
193.110.81.0
194.242.2.2 194.242.2.3
4.2.2.1 4.2.2.2
37.235.1.174
91.239.100.100
80.80.80.80
"
OVERSEAS_PROBE_DOMAIN="chatgpt.com"
OVERSEAS_DNS_TTL=300
OVERSEAS_DNS_STATE=/var/run/directstatus-overseas-dns.state
OVERSEAS_PROBE_STATE=/var/run/directstatus-overseas-probe.state
# [v10.2] 候选 DNS 的"应用延迟"实测排名: 每行 <epoch> <DNS> <dns_ms> <tls_ms> <ip> <ok|bad>, 按总分升序
DNS_RANK_STATE=/var/run/directstatus-dns-rank.state
# 菜单栏点"立即测速并切换"时 touch 这个文件(菜单以普通用户跑, /var/run 写不进, 放 /tmp),
# 引擎(root)下一轮读到就强制重测, 不等 TTL。
DNS_FORCE_FLAG=/tmp/directstatus-dns-force.flag
VERBOSE_LOG=1           # 1 = 把每次失败的 route 操作写入日志
# [v9.3] 外置全量网段清单: 存在就用它(整段中国IP空间), 不存在退回内置 STATIC_NETS
STATIC_NETS_FILE=/usr/local/etc/china-nets.txt

# ---------- 自动愈合 ----------
#   发现"应该直连的应用却挂在隧道里"就立刻补直连路由(关不掉的, 这是核心功能)。
#   老 socket 无法迁移, 只能重启应用; 但绝不粗暴地定时杀进程 ——
#   只有当那条连接"彻底死了"(读写字节数长时间一个字节都不动)才重启。
AUTO_RESTART=1          # 1 = 该直连的连接赖在隧道里就重启该应用(默认开)
AUTO_RESTART_AFTER=300  # 连接在隧道里待多久才开始考虑重启(秒)
ZOMBIE_IDLE=300         # 读写字节数静止多久算僵尸(秒)
MIN_RATE=8192           # 平均吞吐低于这个(字节/秒)也判为没救: 心跳级连接永远等不到"零流量"
AUTO_RESTART_COOLDOWN=3600  # 同一个 socket 两次自动重启的最小间隔(秒)
AUTO_RESTART_MIN_GAP=120    # 同一应用两次重启的硬间隔(秒), 防止连环重启
# [v9.8] 零连接健康检查: 这些应用正常运行必然至少有一条对外连接。
# 自愈 A/B/C 只看得见"赖在隧道里的连接"; 如果应用走直连却自己报网络异常,
# 三条都用不上 —— 2026-10-29 ToDesk 就是这么坏的(到 43.144.11.114:443 的连接
# 在 en0 上好好的, TCP 166ms, 但界面一直转"网络异常")。
HEALTH_APPS="ToDesk WeChat"   # 空格分隔; 只填"主程序名 == 应用名"的(用 pgrep -x 判)
#   别把"空闲时本来就没连接"的应用放进来(比如红果待机时 0 连接, 会被误重启)
HEALTH_GRACE=180          # 连续多少秒没有任何对外连接才判定为坏
HEALTH_RESTART_GAP=1800   # 同一应用两次健康重启的最小间隔(秒)
AUTO_LEARN_NET=1        # 1 = 把出现 >=2 个 IP 的 /16 整段拉直
# 例外白名单: 这些 IP / 前缀即使出现在隧道里也不拉直(空格分隔, 支持前缀, 如 1.2.3. 或 8.8.8.8)
# 一般留空。如果某个应用确实必须走隧道(例如要访问境外服务器), 把它的 IP 写进来。
HEAL_SKIP=""

# ---------- 固定直连目标 ----------
#   39.107.136.84 / 115.159.209.161 —— SVN 服务器
#   223.5.5.5 / 119.29.29.29 —— 国内 DNS 服务器
TARGETS="39.107.136.84 115.159.209.161 223.5.5.5 119.29.29.29"

# 国内 DNS(纠正用)
# 候选 DNS。写 GW 会被替换成当前默认网关（路由器），它通常离你最近、答案最"接地气"：
# 2026-10-24 的教训 —— 223.5.5.5 这些公共 DNS 解析 open.weixin.qq.com 给出 140.207.x，
# 而那条线路上 140.207.x 完全不可达；路由器给的 203.205.x 反而通。
DNS_GOOD="GW 223.5.5.5 119.29.29.29 223.6.6.6 114.114.114.114"
# 答案可达性监看：解析这些域名后，TCP 443 必须能连上，否则换一个 DNS 再试
DNS_WATCH="open.weixin.qq.com"
# 清理 utun 上残留的 IPv6 默认路由（多个默认路由且物理网卡没有全局 IPv6 时才动手）
CLEAN_IPV6=1

# ---------- 需要直连的应用 ----------
# 用 "|" 分隔; 支持中文/带空格的应用名(pgrep -f 全命令行匹配)
DYNAMIC_APPS="ToDesk|WeChat|红果"

# 这些应用的域名(解析出的 IP 也纳入直连, 覆盖 lsof 尚未观察到的服务器)
DYNAMIC_DOMAINS="www.todesk.com todesk.com conn.todesk.com api.todesk.com
login.weixin.qq.com weixin.qq.com wx.qq.com short.weixin.qq.com long.weixin.qq.com szshort.weixin.qq.com dns.weixin.qq.com
mmsns.qpic.cn szmmsns.qpic.cn wx.qlogo.cn qpic.cn up.qpic.cn mmbiz.qpic.cn
www.bilibili.com bilibili.com api.bilibili.com passport.bilibili.com space.bilibili.com
search.bilibili.com data.bilibili.com live.bilibili.com api.live.bilibili.com
broadcastlv.chat.bilibili.com api.vc.bilibili.com grpc.biliapi.net api.biliapi.net b23.tv
i0.hdslb.com i1.hdslb.com i2.hdslb.com s1.hdslb.com s2.hdslb.com s3.hdslb.com
upos-sz-mirrorcos.bilivideo.com upos-sz-mirrorali.bilivideo.com upos-sz-mirrorhw.bilivideo.com
upos-sz-mirror08c.bilivideo.com upos-sz-mirrorbd.bilivideo.com
cn-hk-eq-bcache-01.bilivideo.com cn-sh-eq-bcache-01.bilivideo.com
cn-gd-eq-bcache-01.bilivideo.com cn-zj-eq-bcache-01.bilivideo.com
cn-bj-eq-bcache-01.bilivideo.com cn-cq-eq-bcache-01.bilivideo.com
www.douyin.com douyin.com api.zijieapi.com mcs.zijieapi.com mon.zijieapi.com
v3-web.douyinvod.com v26-web.douyinvod.com p3-sign.douyinpic.com p6-sign.douyinpic.com"

STATE=/var/run/todesk-direct-routes.state   # 旧版用, 保留兼容不再读写
POOL=/var/run/directstatus-pool.state       # [v9] 直连池, 每行 "ip 最后出现时间"
POOL_TTL=604800                             # 7 天没再出现才从池里剔除
POOL_MAX=400                                # 池上限, 防止路由表无限膨胀
MAX_IPS_PER_APP=40          # 单应用最多学习多少个 IP, 防止路由表膨胀
ROUTE_LOG=/var/log/svn-routes.log

# 网段级直连
#   微信/腾讯系: 101.91 111.10 112.65 117.185 120.204 124.156 140.207 182.50 183.192 221.181 36.155 36.156 58.60
#   微信图片/头像 CDN(实测 96 个解析 IP 里 26 个掉进隧道, 集中在下面这些段):
#     109.244(腾讯) 1.13(联通广东) 45.253 123.125(北京) 120.53(腾讯) 175.27(腾讯)
#     43.137 43.141 43.171 42.187 114.132 —— 均为腾讯云/国内 IDC
#   B站/哔哩哔哩(实测解析): 124.14 124.192 124.193 124.200 124.202 106.13 223.210 139.159 119.3 182.61 116.132 47.119
#   红果/抖音系(实测解析): 122.14 101.104 101.126 111.47 111.48 211.161 101.198
#   [v9.2] 红果视频 CDN 实测(89 个 IP / 22 段): 补齐 21 个段，见文件末尾 STATIC_NETS
STATIC_NETS="101.91.0.0/16 111.10.0.0/16 112.65.0.0/16 117.185.0.0/16 120.204.0.0/16
124.156.0.0/16 140.207.0.0/16 182.50.0.0/16 183.192.0.0/16 221.181.0.0/16
36.155.0.0/16 36.156.0.0/16 58.60.0.0/16
109.244.0.0/16 1.13.0.0/16 45.253.0.0/16 123.125.0.0/16 120.53.0.0/16 175.27.0.0/16
43.137.0.0/16 43.141.0.0/16 43.171.0.0/16 42.187.0.0/16 114.132.0.0/16
124.14.0.0/16 124.192.0.0/16 124.193.0.0/16 124.200.0.0/16 124.202.0.0/16
106.13.0.0/16 223.210.0.0/16 139.159.0.0/16 119.3.0.0/16 182.61.0.0/16
116.132.0.0/16 47.119.0.0/16
122.14.0.0/16 101.104.0.0/16 101.126.0.0/16 111.47.0.0/16 111.48.0.0/16
211.161.0.0/16 101.198.0.0/16
123.129.0.0/16 116.136.0.0/16 218.60.0.0/16 119.167.0.0/16 123.6.0.0/16
121.29.0.0/16 124.95.0.0/16 119.249.0.0/16 221.194.0.0/16 111.161.0.0/16
120.52.0.0/16 218.24.0.0/16 101.73.0.0/16 116.130.0.0/16 218.61.0.0/16
27.221.0.0/16 27.222.0.0/16 116.196.0.0/16 119.250.0.0/16 125.36.0.0/16
202.108.0.0/16
"

# 需要走隧道 DNS 解析的境外域族(被污染/被墙的站点)
OVERSEAS_DOMAINS="chatgpt.com openai.com oaistatic.com oaiusercontent.com chat.com
google.com gstatic.com googleapis.com googleusercontent.com googlevideo.com youtube.com ytimg.com ggpht.com
x.com twitter.com twimg.com t.co
facebook.com fbcdn.net instagram.com cdninstagram.com whatsapp.com whatsapp.net
telegram.org t.me wikipedia.org wikimedia.org
discord.com discordapp.com discord.gg reddit.com redd.it redditstatic.com
medium.com quora.com pinterest.com tumblr.com dropbox.com slack.com
netflix.com nflxvideo.net twitch.tv ttvnw.net spotify.com scdn.co
anthropic.com claude.ai openrouter.ai huggingface.co perplexity.ai duckduckgo.com
proton.me protonmail.com signal.org githubusercontent.com"

RESOLVER_DIR=/etc/resolver
RESOLVER_GW_STATE=/var/run/ahaspeed-tun-dns.state

# ---------- [v9.9] 国外延迟探针 + DNS 预热 ----------
# 移植自 Windows 1.5.8，解决同一个问题："国外到底慢不慢、慢在哪、能怎么降"。
# Windows 端实测（洛杉矶节点）：首字节 1549ms = DNS 700–890 + TLS 670 + 响应 200–430。
# 换哪家海外 DNS 都是 1.3 秒 —— 那是隧道 UDP 往返的代价，不是选错服务器。
# 唯一能省掉的是 DNS 那一段：提前解析好喂进系统缓存，首访就不用再等。
#
# 注意 macOS 的 curl 用 LibreSSL，不像 Windows 的 schannel 会多一次 TLS 重协商，
# 所以这里量出来的握手时间比 Windows 端少约 300ms，更接近浏览器的真实体感。
ENABLE_PROBE=1          # 1 = 每 PROBE_EVERY 秒量一次"打开国外网页要等多久"
PROBE_EVERY=300
PROBE_URL="https://www.gstatic.com/generate_204"
ENABLE_PREHEAT=1        # 1 = 每 PREHEAT_EVERY 秒提前解析常用境外域名（喂系统缓存）
PREHEAT_EVERY=120
# 只放"常去、且必须走境外 DNS"的站。11 个并发解析总耗时约等于 1 个（都在等同一批往返）。
# ⚠️ 这里每个域名都必须在 OVERSEAS_DOMAINS 里，否则解析会走国内 DNS，
#    等于把可能被污染的答案提前塞进缓存（预热反而有害）。改名单时先对一下。
PREHEAT_DOMAINS="www.google.com www.youtube.com i.ytimg.com raw.githubusercontent.com www.wikipedia.org x.com www.instagram.com chatgpt.com www.reddit.com www.netflix.com www.gstatic.com"
PROBE_STATE=/var/run/directstatus-probe.state
PREHEAT_STATE=/var/run/directstatus-preheat.state

# ---------- [v10.1] 应用延迟: 你真正在用的 App 各自要等多久 ----------
# "国外延迟"探针量的是 gstatic 204，回答"外网整体通不通"；
# 这里量的是具体 App 自己的域名: 解析多久(DNS)、连到服务器多久(IP)、握手多久(TLS)。
# 格式: 显示名=域名，空格分隔；写不写 https 都行(只取域名)。改 conf 可覆盖。
ENABLE_APP_LATENCY=1
APP_LATENCY_EVERY=120
APP_LATENCY_TARGETS="ChatGPT=chatgpt.com WeChat=open.weixin.qq.com"
APP_LATENCY_STATE=/var/run/directstatus-app-latency.state

# ---------- [v10.4] Apple 系统更新 CDN 直连加速 ----------
# 开 VPN 时 Apple 更新下载域名若被隧道 DNS 解到海外/慢节点会极慢; 把实测最快的
# 联通 CDN IP 直连 + hosts 锁定到首选(第 1 个) IP, 系统更新全程走物理宽带。
# APPLE_CDN_IPS 按速度从快到慢排列; 换宽带/换城市后节点若变慢可改 conf 覆盖。
ENABLE_APPLE_CDN_DIRECT=1
APPLE_CDN_HOSTS="updates.cdn-apple.com"
APPLE_CDN_IPS="221.195.4.41 60.9.0.84 218.12.78.91 218.12.78.92"
APPLE_CDN_STATE=/var/run/directstatus-apple-cdn.state

# [v10.5] 手动「立即刷新」标志文件(由 launchd WatchPaths 监听)与重连冷却
REFRESH_FLAG=/tmp/directstatus-refresh.flag
MANUAL_RESTART_COOLDOWN=120

# ---------- 外部配置覆盖(分发给同事时改这里, 不动脚本本体) ----------
CONF=/usr/local/etc/directstatus.conf
[ -r "$CONF" ] && . "$CONF"

# [v10.5] 判断本轮是否由菜单「立即刷新」触发(文件 mtime 比上次处理的戳新)
MANUAL_REFRESH=0
REFRESH_STAMP=/var/run/directstatus-refresh.stamp
if [ -f "$REFRESH_FLAG" ] && [ -w /var/run ]; then
    _req_m=$(/usr/bin/stat -f %m "$REFRESH_FLAG" 2>/dev/null || echo 0)
    _done_m=$(/usr/bin/stat -f %m "$REFRESH_STAMP" 2>/dev/null || echo 0)
    if [ "$_req_m" -gt "$_done_m" ]; then
        MANUAL_REFRESH=1
        /usr/bin/touch "$REFRESH_STAMP" 2>/dev/null
    fi
fi

GW=$(/sbin/route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
# 把候选里的 GW 占位换成真实网关
DNS_GOOD=$(echo "$DNS_GOOD" | /usr/bin/sed "s/\bGW\b/${GW:-192.168.1.1}/g")
IFACE=$(/sbin/route -n get default 2>/dev/null | awk '/interface:/{print $2}')
[ -z "$GW" ] || [ -z "$IFACE" ] && exit 0

# DHCP 换地址后，网关与接口可以不变，但内核路由仍可能引用旧 IFA。
SOURCE_IP=$(/usr/sbin/ipconfig getifaddr "$IFACE" 2>/dev/null)
[ -n "$SOURCE_IP" ] || exit 0
route_source() {
    awk '/sockaddrs:.*IFA/ { getline; source=$NF } END { print source }'
}
route_matches() {
    local info="$1"
    [ "$(printf '%s\n' "$info" | awk '/gateway:/{print $2; exit}')" = "$GW" ] &&
    [ "$(printf '%s\n' "$info" | awk '/interface:/{print $2; exit}')" = "$IFACE" ] &&
    [ "$(printf '%s\n' "$info" | route_source)" = "$SOURCE_IP" ]
}
log() {
    [ "$VERBOSE_LOG" = "1" ] || return 0
    {
        printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$ROUTE_LOG"
        n=$(tail -400 "$ROUTE_LOG" 2>/dev/null | wc -l)
        if [ "${n:-0}" -gt 300 ]; then
            tail -300 "$ROUTE_LOG" > "$ROUTE_LOG.tmp" && mv "$ROUTE_LOG.tmp" "$ROUTE_LOG"
        fi
    } 2>/dev/null
    return 0
}

# ---------- DNS 被篡改时的现场记录 ----------
# 谁改的没法从 shell 里证明，但"那一刻哪些 VPN/代理类进程活着"足够下次反查。
# 名单是启发式，宁可多列几个；匹配不到就写"没有"。
DNS_LOG=/var/log/directstatus-dns.log
DNS_SUSPECT_HINTS="AHAspeed xedge tailscaled tailscale clash mihomo v2ray xray sing-box wireguard openvpn AnyConnect GlobalProtect zerotier EasyConnect trojan"

dns_suspects() {
    _dns=$(printf '%s' "$1" | /usr/bin/sed 's/[[:space:]]*$//')
    _svc="$2"
    {
        printf '=== %s  DNS 被改成 [%s]（服务: %s）===\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$_dns" "$_svc"
        printf '  隧道网卡: '
        ifconfig 2>/dev/null | awk '/^[a-z]/{ ifc = ($1 ~ /^utun/) ? $1 : "" } /inet /{ if (ifc != "") printf "%s(%s) ", ifc, $2 }'
        printf '\n  可疑进程:\n'
        _hits=0
        for _h in $DNS_SUSPECT_HINTS; do
            _out=$(/usr/bin/pgrep -fil "$_h" 2>/dev/null | head -3)
            [ -z "$_out" ] && continue
            while IFS= read -r _l; do
                [ -z "$_l" ] && continue
                printf '    %s\n' "$_l"
                _hits=$((_hits + 1))
            done <<EOF
$_out
EOF
        done
        [ "$_hits" -eq 0 ] && printf '    （没匹配到已知的 VPN/代理类进程）\n'
        printf '  注: 名单是启发式线索，不等于证据；改 DNS 的通常就是上面某个客户端在重连。\n\n'
    } >> "$DNS_LOG" 2>/dev/null
    _n=$(wc -l < "$DNS_LOG" 2>/dev/null || echo 0)
    if [ "${_n:-0}" -gt 400 ]; then
        tail -250 "$DNS_LOG" > "$DNS_LOG.tmp" && mv "$DNS_LOG.tmp" "$DNS_LOG" 2>/dev/null
    fi
    heal_log "DNS 被改成 ${_dns}，已改回；嫌疑清单见 /var/log/directstatus-dns.log"
}

# ---------- DNS 可用性探测 ----------
# 自愈不能把 DNS 设成"配置里写着、实际连不上"的服务器。
# 2026-10-22 就翻过车：223.5.5.5 和 119.29.29.29 同时不可达，引擎照旧每小时改回它们，
# 结果所有域名解析都超时（GitHub Desktop 的 fetch 卡住就是这个原因）。
# 现在先探活、挑能用的；全都不通就退回路由器（DHCP 下发的那个）。
DNS_CACHE=/var/run/directstatus-dns-live
DNS_CACHE_TTL=600

dns_alive() {
    _r=$(/usr/bin/dig @"$1" +short +time=1 +tries=1 www.apple.com A 2>/dev/null \
         | /usr/bin/grep -E '^[0-9]+\.' | head -1)
    [ -n "$_r" ]
}

# 光能应答不算数，还得看它给的地址能不能连。
# 2026-10-24：公共 DNS 解析 open.weixin.qq.com 给 140.207.x，那条线路上 443 全死；
# 路由器给的 203.205.x 能通。只看"DNS 活着"会一直选中错的那个。
dns_answer_ok() {
    _srv="$1"
    for _d in $DNS_WATCH; do
        _ip=$(/usr/bin/dig @"$_srv" +short +time=1 +tries=1 A "$_d" 2>/dev/null \
              | /usr/bin/grep -E '^[0-9]+\.' | head -1)
        [ -z "$_ip" ] && return 1
        /usr/bin/nc -z -G 2 "$_ip" 443 >/dev/null 2>&1 || return 1
    done
    return 0
}

dns_pick() {
    _out=""
    for _c in $DNS_GOOD; do
        dns_alive "$_c" || continue
        if ! dns_answer_ok "$_c"; then
            log "DNS ${_c} 能应答但答案不可达，跳过"
            continue
        fi
        _out="$_out $_c"
        [ "$(echo $_out | /usr/bin/wc -w | /usr/bin/tr -d ' ')" -ge 2 ] && break
    done
    _out=$(echo $_out | /usr/bin/sed 's/^ *//')
    [ -z "$_out" ] && _out="$GW"
    echo "$_out"
}

# ---------- [v10.2] 国外 DNS 按"应用延迟"实测排名 ----------
# 每个候选 DNS 都用 ChatGPT 域名(chatgpt.com)真查一遍:
#   dns_ms = dig 的 Query time —— 菜单"应用延迟 DNS xxxms"那个数
#   tls_ms = 对返回 IP 做 TLS 握手 —— 顺便淘汰国内 DNS 给的假地址(108.160.x/31.13.x)
# 总分 = dns_ms + tls_ms, 越低越好。ChatGPT 永远排在第一位被测(唯一的探测域名)。
# 输出 detail: "<dns_ms> <tls_ms> <ip>"; 任一步失败返回 1。
dns_probe_full() {
    _srv="$1"
    _dom="$2"
    # 隧道里 DNS 往返本身就要 1-2 秒, +time=2 太紧会误判成不可用 -> 给 4 秒
    _raw=$(/usr/bin/dig @"$_srv" +time=4 +tries=1 A "$_dom" 2>/dev/null) || return 1
    _ip=$(printf '%s\n' "$_raw" | /usr/bin/awk '/^;; ANSWER SECTION:/{f=1;next} f&&$4=="A"{print $5;exit}')
    _dnsms=$(printf '%s\n' "$_raw" | /usr/bin/awk '/Query time:/{print $4;exit}')
    [ -z "$_ip" ] && return 1
    case "$_dnsms" in ''|*[!0-9]*) _dnsms=0 ;; esac
    # 必须真的能打开(2xx/3xx): 只看 TLS 握手时长会把被污染的假地址(31.13.x/108.160.x)
    # 也算成可用 —— 那种连接握手能完成, 但证书/响应不对。
    _resp=$(/usr/bin/curl --noproxy '*' -s -o /dev/null --max-time 4 --resolve "$_dom:443:$_ip" \
         -w '%{http_code} %{time_appconnect}' "https://$_dom/" 2>/dev/null)
    _code=$(printf '%s' "$_resp" | /usr/bin/awk '{print $1}')
    _t=$(printf '%s' "$_resp" | /usr/bin/awk '{print $2}')
    case "$_code" in 2*|3*) ;; *) return 1 ;; esac
    case "$_t" in ''|*[!0-9.]*) return 1 ;; esac
    _tlsm=$(/usr/bin/awk -v t="$_t" 'BEGIN{printf "%d", t*1000}')
    [ "${_tlsm:-0}" -le 0 ] && return 1
    printf '%s %s %s\n' "$_dnsms" "$_tlsm" "$_ip"
}

# 输出: "<总分ms> <首选DNS> <备选DNS>"；全都不可用返回 1。
# 同时把完整梯队写进 DNS_RANK_STATE: 第 1 行 epoch, 其后每行 "<DNS> <dns_ms> <tls_ms> <ip> <ok|bad>",
# 按总分升序 —— 菜单"DNS 梯队"直接读它, 第一名就是当前应切换到的 DNS。
# $1 = 当前首选(可空)。若它仍可用且不比最优慢 20% 以上, 就保持不动 ——
# 否则每轮测量都会因为几十毫秒的抖动换一次 DNS, 每次都 flush 缓存, 反而更慢。
# 注意: 隧道 DNS(TUN_GW) 不参与候选。它一旦被写进 resolver, 隧道一断所有境外域名
# 立刻全瞎, 而且要等下一轮探测才会改回来。公共 DNS 与隧道状态无关, 更稳。
overseas_dns_select() {
    _cur="$1"
    # 候选逐个串行测太慢(隧道里每个最多 8 秒) -> 并行测, 各写一个临时文件再拼回
    _probdir=$(/usr/bin/mktemp -d /tmp/directstatus-dnsprobe.XXXXXX 2>/dev/null) || return 1
    _pi=0
    _pids=""
    for _c in $OVERSEAS_DNS_CANDIDATES; do
        [ "$_c" = "$GW" ] && continue
        _pi=$((_pi + 1))
        _pf="$_probdir/$(/usr/bin/printf '%02d' "$_pi")"
        (
            if _detail=$(dns_probe_full "$_c" "$OVERSEAS_PROBE_DOMAIN"); then
                set -- $_detail
                printf '%s %s %s %s %s\n' "$(( $1 + $2 ))" "$_c" "$1" "$2" "$3"
            else
                printf '999999 %s -1 -1 -\n' "$_c"
            fi
        ) > "$_pf" 2>/dev/null &
        _pids="$_pids $!"
    done
    [ -n "$_pids" ] && wait $_pids 2>/dev/null
    _rows=""
    for _pf in "$_probdir"/*; do
        [ -f "$_pf" ] || continue
        _rows="${_rows}$(/bin/cat "$_pf")"$'\n'
        /bin/rm -f "$_pf" 2>/dev/null
    done
    /bin/rmdir "$_probdir" 2>/dev/null
    [ -z "$_rows" ] && return 1

    _sorted=$(printf '%s' "$_rows" | /usr/bin/sort -n -k1,1)
    _now=$(/bin/date +%s)

    # 排名落盘, 原子替换, 免得菜单读到半截
    _rank_tmp=$(/usr/bin/mktemp /tmp/directstatus-dnsrank.XXXXXX 2>/dev/null)
    if [ -n "$_rank_tmp" ]; then
        /bin/chmod 644 "$_rank_tmp" 2>/dev/null
        {
            printf '%s\n' "$_now"
            printf '%s\n' "$_sorted" | /usr/bin/awk '{print $2, $3, $4, $5, ($3<0?"bad":"ok")}'
        } > "$_rank_tmp" 2>/dev/null
        /bin/mv -f "$_rank_tmp" "$DNS_RANK_STATE" 2>/dev/null || /bin/rm -f "$_rank_tmp"
        /bin/chmod 644 "$DNS_RANK_STATE" 2>/dev/null
    fi

    _best_ms=$(printf '%s\n' "$_sorted" | /usr/bin/awk 'NR==1{print $1}')
    _best_dms=$(printf '%s\n' "$_sorted" | /usr/bin/awk 'NR==1{print $3}')
    _best_dns=$(printf '%s\n' "$_sorted" | /usr/bin/awk 'NR==1{print $2}')
    # 全军覆没(第一名 dns_ms=-1)时不要拿假 DNS 去切换
    case "$_best_dms" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_best_dms" -lt 0 ] && return 1

    if [ -n "$_cur" ] && [ "$_cur" != "$_best_dns" ]; then
        _cur_ms=$(printf '%s\n' "$_sorted" | /usr/bin/awk -v c="$_cur" '$2==c{print $1; exit}')
        if [ -n "$_cur_ms" ] && [ "$_cur_ms" -lt 999999 ] \
           && [ $((_cur_ms * 100)) -le $((_best_ms * 120)) ]; then
            _best_ms="$_cur_ms"
            _best_dns="$_cur"
        fi
    fi

    _second=$(printf '%s\n' "$_sorted" | /usr/bin/awk -v a="$_best_dns" '$2!=a && $3>=0{print $2; exit}')
    printf '%s %s %s\n' "$_best_ms" "$_best_dns" "$_second"
}

# ---------- 清理 utun 上残留的 IPv6 默认路由 ----------
# 各家 VPN 客户端退出后经常留下 IPv6 默认路由，指向已经没地址的 utun。
# 物理网卡没有全局 IPv6 时这些路由是纯干扰：浏览器仍会去试 AAAA，立即失败，
# 于是报 ERR_ADDRESS_INVALID（Unity 微信登录就栽在这）。
clean_ipv6_routes() {
    [ "${CLEAN_IPV6:-1}" = "1" ] || return 0
    # 物理网卡有正经 IPv6 就别动
    if /sbin/ifconfig "$IFACE" 2>/dev/null | /usr/bin/grep 'inet6' \
        | /usr/bin/grep -v 'fe80' | /usr/bin/grep -qv '::1'; then
        return 0
    fi
    _defs=$(/usr/sbin/netstat -rn -f inet6 2>/dev/null \
            | /usr/bin/awk '$1=="default"{print $NF}' \
            | /usr/bin/grep -E '^utun[0-9]+$' | /usr/bin/sort -u)
    [ -z "$_defs" ] && return 0
    # 只有一条时可能是真的在用，保守起见不动；多条一定是残骸
    _n=$(echo "$_defs" | /usr/bin/grep -c .)
    [ "${_n:-0}" -lt 2 ] && return 0
    for _i in $_defs; do
        if /sbin/route -n delete -inet6 default -ifscope "$_i" >/dev/null 2>&1; then
            log "清理残留 IPv6 默认路由: $_i"
        fi
    done
}

# ---------- 单实例锁 ----------
# 同一个引擎可能被三处同时叫起: launchd 每分钟、kickstart -k、apply-update 里手工跑一次。
# 并发写日志会把行写花（轮转时 tail -300 可能读到写了一半的行），并发改路由表也没意义。
# 用 mkdir 的原子性拿锁；锁里的 pid 还活着且没过期，才算"真的有人在跑"，否则当僵尸锁接管。
LOCK=${LOCK:-/var/run/directstatus-engine.lock}
[ -w /var/run ] || LOCK="/tmp/directstatus-engine.lock"
LOCK_TTL=180

lock_acquire() {
    if /bin/mkdir "$LOCK" 2>/dev/null; then
        echo $$ > "$LOCK/pid" 2>/dev/null
        return 0
    fi
    _pid=$(/bin/cat "$LOCK/pid" 2>/dev/null)
    _age=$(( $(/bin/date +%s) - $(/usr/bin/stat -f %m "$LOCK" 2>/dev/null || echo 0) ))
    if [ -n "$_pid" ] && /bin/kill -0 "$_pid" 2>/dev/null && [ "$_age" -lt "$LOCK_TTL" ]; then
        return 1
    fi
    /bin/rm -rf "$LOCK" 2>/dev/null
    if /bin/mkdir "$LOCK" 2>/dev/null; then
        echo $$ > "$LOCK/pid" 2>/dev/null
        return 0
    fi
    return 1
}

lock_release() { /bin/rm -rf "$LOCK" 2>/dev/null; }

if ! lock_acquire; then
    log "另一实例正在运行（pid $(/bin/cat "$LOCK/pid" 2>/dev/null)），本轮跳过"
    exit 0
fi
trap 'lock_release' EXIT INT TERM

# 顺手清掉残留的 IPv6 默认路由（它们会让浏览器去试 IPv6 然后秒失败）
clean_ipv6_routes

# 愈合事件单独记一份干净的日志, 菜单里只显示这些(不掺 verbose 的失败噪音)
HEAL_LOG=/var/log/directstatus-heal.log
heal_log() {
    {
        printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$HEAL_LOG"
        n=$(wc -l < "$HEAL_LOG" 2>/dev/null || echo 0)
        if [ "${n:-0}" -gt 300 ]; then
            tail -150 "$HEAL_LOG" > "$HEAL_LOG.tmp" && mv "$HEAL_LOG.tmp" "$HEAL_LOG"
        fi
    } 2>/dev/null
    return 0
}

# 例外白名单判断: HEAL_SKIP 里的条目命中(前缀或全等)则返回 0 = 跳过愈合
skip_heal() {
    local ip="$1" s
    for s in $HEAL_SKIP; do
        [ -z "$s" ] && continue
        case "$ip" in "$s"|"$s"*) return 0 ;; esac
    done
    return 1
}

# 网段版: 只要 HEAL_SKIP 里有任何条目落在 "a.b." 这一网段内, 整个 /16 都不动
skip_heal_net() {
    local ab="$1" s
    for s in $HEAL_SKIP; do
        [ -z "$s" ] && continue
        case "$s" in "$ab"*) return 0 ;; esac
    done
    return 1
}

is_public() {
    local IFS=.
    set -- $1
    local a=$1 b=$2
    [ -z "$4" ] && return 1
    [ "$a" = 10 ] && return 1
    [ "$a" = 127 ] && return 1
    [ "$a" = 0 ] && return 1
    [ "$a" = 172 ] && [ "$b" -ge 16 ] && [ "$b" -le 31 ] && return 1
    [ "$a" = 192 ] && [ "$b" = 168 ] && return 1
    [ "$a" = 169 ] && [ "$b" = 254 ] && return 1
    [ "$a" = 100 ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ] && return 1
    return 0
}

# 把任意写法归一成 a.b.c.d/len
#   netstat 省略规则: 前缀长度等于该地址的"默认类掩码"时不显示 /len
#   1-126 → /8,  128-191 → /16,  192-223 → /24
#   例: 139.159.0.0/16 显示为 "139.159",  211.161.0.0/16 显示为 "211.161.0/16"
canon() {
    echo "$1" | awk -F/ '{
        ip=$1; len=$2; n=split(ip,o,".");
        while (n<4) { o[++n]=0 }
        if (len=="") {
            if (o[1]<128) len=8
            else if (o[1]<192) len=16
            else if (o[1]<224) len=24
            else len=32
        }
        if (len<=8)      { o[2]=0; o[3]=0; o[4]=0 }
        else if (len<=16){ o[3]=0; o[4]=0 }
        else if (len<=24){ o[4]=0 }
        printf "%d.%d.%d.%d/%d\n", o[1],o[2],o[3],o[4],len
    }'
}

# 默认出口对应的网络服务名(Wi-Fi / 以太网 / ...)
active_service() {
    /usr/sbin/networksetup -listnetworkserviceorder 2>/dev/null \
        | awk -v dev="Device: $1)" '
            /^\([0-9]+\)[ \t]/ { name=$0; sub(/^\([0-9]+\)[ \t]+/,"",name); next }
            index($0, dev) { print name; exit }'
}

# ---- 探测隧道(以 128.0.0.0/1 的出口为准) ----
TUN_GW=$(/sbin/route -n get 128.0.0.1 2>/dev/null | awk '/gateway:/{print $2}')
TUN_IF=$(/sbin/route -n get 128.0.0.1 2>/dev/null | awk '/interface:/{print $2}')
# 点对点 utun 的路由没有 gateway 行(只有 interface:)，网关就是接口的 peer 地址
# (ifconfig: "inet 100.64.164.2 --> 100.64.164.1")。不兜底的话 TUN_GW 恒为空 ->
# TUN_UP 永远是 0 -> 探针/预热/全局补漏整段不跑，菜单永远是"未采样"。
if [ -z "$TUN_GW" ] && [ -n "$TUN_IF" ]; then
    TUN_GW=$(/sbin/ifconfig "$TUN_IF" 2>/dev/null \
             | /usr/bin/awk '/inet /{for(i=1;i<=NF;i++) if($i=="-->"){print $(i+1); exit}}')
fi
TUN_UP=0
[ -n "$TUN_GW" ] && [ -n "$TUN_IF" ] && [ "$TUN_IF" != "$IFACE" ] && TUN_UP=1

# ---- [v6] DNS 自愈: 加速器把 DNS 改成 8.8.8.8/1.1.1.1/隧道地址时掰回国内 ----
if [ "$ENFORCE_DNS" = "1" ]; then
    SVC=$(active_service "$IFACE")
    if [ -n "$SVC" ]; then
        CUR_DNS=$(/usr/sbin/networksetup -getdnsservers "$SVC" 2>/dev/null | tr '\n' ' ')
        # 目标 DNS：5 分钟内缓存住，避免每分钟都去探活
        WANT_DNS=""
        # [v10.5] 手动刷新或切网后旧网关 DNS 已不再走物理网卡时, 立即作废缓存重选
        [ "$MANUAL_REFRESH" = "1" ] && rm -f "$DNS_CACHE" 2>/dev/null
        if [ -f "$DNS_CACHE" ]; then
            _age=$(( $(date +%s) - $(/usr/bin/stat -f %m "$DNS_CACHE" 2>/dev/null || echo 0) ))
            [ "$_age" -lt "$DNS_CACHE_TTL" ] && WANT_DNS=$(/bin/cat "$DNS_CACHE" 2>/dev/null)
            if [ -n "$WANT_DNS" ]; then
                for _d in $WANT_DNS; do
                    _dif=$(/sbin/route -n get "$_d" 2>/dev/null | awk '/interface:/{print $2; exit}')
                    if [ "$_dif" != "$IFACE" ]; then
                        WANT_DNS=""
                        rm -f "$DNS_CACHE" 2>/dev/null
                        break
                    fi
                done
            fi
        fi
        if [ -z "$WANT_DNS" ]; then
            WANT_DNS=$(dns_pick)
            echo "$WANT_DNS" > "$DNS_CACHE" 2>/dev/null
            log "DNS 探活结果: 可用 -> $WANT_DNS"
        fi

        _cur_sorted=$(echo $CUR_DNS | /usr/bin/tr ' ' '\n' | /usr/bin/sort | /usr/bin/tr '\n' ' ')
        _want_sorted=$(echo $WANT_DNS | /usr/bin/tr ' ' '\n' | /usr/bin/sort | /usr/bin/tr '\n' ' ')
        if [ "$_cur_sorted" != "$_want_sorted" ]; then
            dns_suspects "$CUR_DNS" "$SVC"
            # shellcheck disable=SC2086
            if /usr/sbin/networksetup -setdnsservers "$SVC" $WANT_DNS >/dev/null 2>&1; then
                log "DNS 已纠正: $SVC [$CUR_DNS] -> $WANT_DNS"
                /usr/bin/dscacheutil -flushcache 2>/dev/null
                /usr/bin/killall -HUP mDNSResponder 2>/dev/null
            else
                log "DNS 纠正失败: $SVC 当前 [$CUR_DNS] 目标 [$WANT_DNS]"
            fi
        fi
    fi
fi

# ---- 全局模式补漏: 0.0.0.0/1 必须也指向隧道 ----
# 该路由在路由表里登记为 destination=default / mask=128.0.0.0,
# 直接 `route change -net 0.0.0.0/1` 往往不生效, 必须 delete 后再 add。
if [ "$ENABLE_TUN_GLOBAL" = "1" ] && [ "$TUN_UP" = "1" ]; then
    C0_GW=$(/sbin/route -n get 0.0.0.1 2>/dev/null | awk '/gateway:/{print $2}')
    C0_IF=$(/sbin/route -n get 0.0.0.1 2>/dev/null | awk '/interface:/{print $2}')
    if [ "$C0_GW" != "$TUN_GW" ] || [ "$C0_IF" != "$TUN_IF" ]; then
        /sbin/route -n change -net 0.0.0.0/1 "$TUN_GW" >/dev/null 2>&1 \
            || /sbin/route -n change -net 0.0.0.0 -netmask 128.0.0.0 "$TUN_GW" >/dev/null 2>&1
        NOW_IF=$(/sbin/route -n get 0.0.0.1 2>/dev/null | awk '/interface:/{print $2}')
        if [ "$NOW_IF" != "$TUN_IF" ]; then
            /sbin/route -n delete -net 0.0.0.0/1 >/dev/null 2>&1
            /sbin/route -n delete -net 0.0.0.0 -netmask 128.0.0.0 >/dev/null 2>&1
            if /sbin/route -n add -net 0.0.0.0/1 "$TUN_GW" >/dev/null 2>&1; then
                log "已修正 0.0.0.0/1 -> $TUN_GW ($TUN_IF)"
            else
                err=$(/sbin/route -n add -net 0.0.0.0/1 "$TUN_GW" 2>&1 | head -1)
                log "失败: 无法把 0.0.0.0/1 指向 $TUN_GW (原出口 $C0_IF)  $err"
            fi
        fi
    fi
fi

# ---- [v10] 分域 DNS: 国内走国内, 国外走国外 ----
# 默认解析(国内域名)仍由上面的 DNS 自愈保持在国内 DNS 上;
# 这里只给 OVERSEAS_DOMAINS 里的域名单独写 /etc/resolver, 指向实测最快的国外 DNS。
# 隧道在不在都生效 —— 之前的逻辑是"没隧道就删掉 resolver", 结果境外域名退回国内 DNS,
# chatgpt.com 拿到假地址, ChatGPT 就卡在连不上。
if [ "$ENABLE_SPLIT_DNS" = "1" ] && [ "$ENABLE_OVERSEAS_DNS" = "1" ]; then
    _ov_now=$(/bin/date +%s)
    _ov_last=$(/usr/bin/cut -d' ' -f1 "$OVERSEAS_PROBE_STATE" 2>/dev/null)
    _ov_due=1
    case "${_ov_last:-none}" in
        ''|*[!0-9]*) _ov_due=1 ;;
        *) [ $((_ov_now - _ov_last)) -lt "$OVERSEAS_DNS_TTL" ] && _ov_due=0 ;;
    esac
    # [v10.2] 菜单栏点"立即测速并切换"会 touch 此文件 -> 无视 TTL 马上重测
    if [ -f "$DNS_FORCE_FLAG" ]; then
        _ov_due=1
        /bin/rm -f "$DNS_FORCE_FLAG" 2>/dev/null
    fi

    if [ "$_ov_due" = "1" ]; then
        _ov_prev=$(/bin/cat "$OVERSEAS_DNS_STATE" 2>/dev/null)
        _ov_prev1=$(printf '%s\n' "$_ov_prev" | /usr/bin/awk '{print $1}')
        if _ov_sel=$(overseas_dns_select "$_ov_prev1"); then
            read -r _ov_ms _ov_d1 _ov_d2 <<EOF
$_ov_sel
EOF
            printf '%s %s %s\n' "$_ov_now" "$_ov_d1" "$_ov_ms" > "$OVERSEAS_PROBE_STATE" 2>/dev/null
            _ov_want="$_ov_d1"
            [ -n "$_ov_d2" ] && _ov_want="$_ov_d1 $_ov_d2"
            if [ "$_ov_prev" != "$_ov_want" ] || [ ! -f "$RESOLVER_DIR/$OVERSEAS_PROBE_DOMAIN" ]; then
                /bin/mkdir -p "$RESOLVER_DIR" 2>/dev/null
                _ov_n=0
                for _ov_d in $OVERSEAS_DOMAINS; do
                    {
                        printf 'nameserver %s\n' "$_ov_d1"
                        [ -n "$_ov_d2" ] && printf 'nameserver %s\n' "$_ov_d2"
                    } > "$RESOLVER_DIR/$_ov_d" 2>/dev/null && _ov_n=$((_ov_n + 1))
                done
                printf '%s\n' "$_ov_want" > "$OVERSEAS_DNS_STATE" 2>/dev/null
                /usr/bin/dscacheutil -flushcache 2>/dev/null
                /usr/bin/killall -HUP mDNSResponder 2>/dev/null
                log "国外DNS -> ${_ov_want}（${OVERSEAS_PROBE_DOMAIN} 应用延迟 ${_ov_ms}ms，已覆盖 ${_ov_n} 个境外域名）"
            fi
        else
            log "国外DNS 候选全部探测失败，保留现有 /etc/resolver 配置不动"
        fi
    fi
fi

# ---- [v9.9] 国外延迟探针 ----
# 只量首字节（DNS + TCP + TLS + 服务器响应），并拆成三段记账。目的不是跑分，
# 而是回答"该动哪个旋钮"：DNS 大 -> 预热没命中；握手大 -> 节点离得远；等响应大 -> 线路/服务器。
# 状态文件格式一行六字段: <epoch> <code> <dns_ms> <tls_ms> <ttfb_ms> <url>
# 探测失败也写一行（code=000, 三段 -1），否则菜单会一直显示上次的旧数字。
if [ "$ENABLE_PROBE" = "1" ] && [ "$TUN_UP" = "1" ] && [ -n "$PROBE_URL" ]; then
    _pnow=$(/bin/date +%s)
    _plast=$(/usr/bin/cut -d' ' -f1 "$PROBE_STATE" 2>/dev/null)
    if [ -z "$_plast" ] || [ $((_pnow - ${_plast:-0})) -ge "$PROBE_EVERY" ]; then
        _praw=$(/usr/bin/curl -s -o /dev/null --max-time 12 \
                -w '%{http_code} %{time_namelookup} %{time_appconnect} %{time_starttransfer}' \
                "$PROBE_URL" 2>/dev/null)
        _pcode=${_praw%% *}
        _prest=${_praw#* }; _pnl=${_prest%% *}
        _prest=${_prest#* }; _pap=${_prest%% *}
        _pst=${_prest#* }
        case "${_pcode:-000}" in
            2*|3*)
                _pms=$(/usr/bin/awk -v nl="${_pnl:-0}" -v ap="${_pap:-0}" -v st="${_pst:-0}" \
                       'BEGIN{ printf "%d %d %d", nl*1000, (ap>0 ? (ap-nl)*1000 : -1), st*1000 }')
                # _pms 必须加引号: 它是 "dns tls ttfb" 三个字段, 不加会被 printf 当成
                # 三个参数而触发格式循环, 输出成两行
                printf '%s %s %s %s\n' "$_pnow" "$_pcode" "$_pms" "$PROBE_URL" > "$PROBE_STATE" 2>/dev/null
                ;;
            *)
                printf '%s %s -1 -1 -1 %s\n' "$_pnow" "${_pcode:-000}" "$PROBE_URL" > "$PROBE_STATE" 2>/dev/null
                log "国外延迟探针未通过（${_pcode:-无响应}）—— 国外站点可能打不开, 先看加速器节点"
                ;;
        esac
    fi
fi

# ---- [v9.9] DNS 预热 ----
# 冷查一次境外域名要 0.7–1.3 秒（都是隧道往返），命中缓存只要 5–10 毫秒；
# 而"打开一个国外网页"的一多半时间就花在"这个域名还没被解析过"上。
# 这里提前并发解析，喂进 mDNSResponder。只走系统解析器、不发 TCP 连接；
# 隧道不在时整个跳过（否则会把被污染的国内答案喂进缓存）。
# 状态文件一行四字段: <epoch> <成功数> <总数> <耗时ms>
if [ "$ENABLE_PREHEAT" = "1" ] && [ "$TUN_UP" = "1" ] && [ -n "$PREHEAT_DOMAINS" ]; then
    _hnow=$(/bin/date +%s)
    _hlast=$(/usr/bin/cut -d' ' -f1 "$PREHEAT_STATE" 2>/dev/null)
    if [ -z "$_hlast" ] || [ $((_hnow - ${_hlast:-0})) -ge "$PREHEAT_EVERY" ]; then
        _hbeg=$(/bin/date +%s)
        _hokf=$(/usr/bin/mktemp /tmp/directstatus-preheat.XXXXXX 2>/dev/null)
        _hcnt=0
        if [ -n "$_hokf" ]; then
            for _hd in $PREHEAT_DOMAINS; do
                _hcnt=$((_hcnt + 1))
                ( /usr/bin/dscacheutil -q host -a name "$_hd" 2>/dev/null \
                  | /usr/bin/grep -q '^ip_address' && /bin/echo ok >> "$_hokf" ) &
            done
            wait
        fi
        _hok=0
        [ -n "$_hokf" ] && _hok=$(/usr/bin/grep -c . "$_hokf" 2>/dev/null)
        [ -z "$_hok" ] && _hok=0
        [ -n "$_hokf" ] && /bin/rm -f "$_hokf" 2>/dev/null
        _hend=$(/bin/date +%s)
        printf '%s %s %s %s\n' "$_hnow" "$_hok" "$_hcnt" "$((_hend - _hbeg))" > "$PREHEAT_STATE" 2>/dev/null
        # 全部失败才是硬信号（隧道里 DNS 已不通）；成功几个是常态，不写日志免得刷屏
        if [ "$_hcnt" -gt 0 ] && [ "$_hok" -eq 0 ]; then
            log "DNS 预热全部失败（$_hcnt 个域名）—— 隧道里的 DNS 可能不通, 国外站点会打不开"
        fi
    fi
fi

# ---- [v10.1] 应用延迟: DNS 解析 + IP 建连 + TLS 握手 ----
# 每个目标量三样(单位 ms):
#   dns_ms : 该域名实际会用的 DNS 服务器上的真实查询耗时(不走系统缓存, 每次都真查)
#            境外域名 -> /etc/resolver/<后缀> 里的 nameserver; 国内域名 -> 系统默认 DNS
#   ip_ms  : 到该 IP 的往返延迟 —— 优先 ICMP ping 平均 RTT；国外地址禁 ping 时退而
#            用 TLS 握手时长代替（src 字段标 tls，菜单显示 *）。隧道下 TCP 建连由
#            本地协议栈应答，恒 ~0ms，不能当延迟用。
#   tls_ms : TLS 握手耗时 = time_appconnect - time_connect
# 状态文件一行: <epoch> <名字> <域名> <IP> <HTTP码> <dns_ms> <ip_ms> <tls_ms> <nl_ms> <ip_src>
#   行的顺序 = APP_LATENCY_TARGETS 里的顺序(菜单第一条摘要取它)。失败项写 -1。
if [ "$ENABLE_APP_LATENCY" = "1" ] && [ -n "$APP_LATENCY_TARGETS" ]; then
    _alnow=$(/bin/date +%s)
    # 状态文件是多行(每个 App 一行)，只取第一行的 epoch；cut 会把每行都吐出来
    _allast=$(/usr/bin/awk 'NR==1{print $1}' "$APP_LATENCY_STATE" 2>/dev/null)
    if [ -z "$_allast" ] || [ $((_alnow - ${_allast:-0})) -ge "$APP_LATENCY_EVERY" ]; then
        _altmp=$(/usr/bin/mktemp /tmp/directstatus-applat.XXXXXX 2>/dev/null)
        # mktemp 建出来是 0600 root，菜单(status.sh 以登录用户跑)读不到 —— 先放开
        [ -n "$_altmp" ] && /bin/chmod 644 "$_altmp" 2>/dev/null
        if [ -n "$_altmp" ]; then
            _al_idx=0
            for _alitem in $APP_LATENCY_TARGETS; do
                _al_idx=$((_al_idx + 1))
                # 每个目标各写一个带序号的临时文件：并行跑完后按配置顺序拼回去，
                # 否则谁先 POST 完谁在前，菜单摘要的头一条每次都变。
                _alout="${_altmp}.$(/usr/bin/printf '%02d' "$_al_idx")"
                (
                    _alname=${_alitem%%=*}
                    _aldom=${_alitem#*=}
                    _aldom=${_aldom#https://}
                    _aldom=${_aldom%%/*}
                    # 1) DNS: /etc/resolver 按后缀匹配该域名实际会用的 DNS；没有就用系统默认
                    _alsrv=""
                    _alwalk="$_aldom"
                    while [ -n "$_alwalk" ]; do
                        if [ -r "/etc/resolver/$_alwalk" ]; then
                            _alsrv=$(/usr/bin/awk '/^nameserver/{print $2; exit}' "/etc/resolver/$_alwalk")
                            break
                        fi
                        case "$_alwalk" in
                            *.*) _alwalk="${_alwalk#*.}" ;;
                            *) break ;;
                        esac
                    done
                    [ -z "$_alsrv" ] && _alsrv=$(/usr/sbin/scutil --dns 2>/dev/null \
                                                 | /usr/bin/awk '/nameserver\[0\]/{print $3; exit}')
                    _aldns=-1
                    if [ -n "$_alsrv" ]; then
                        _alq=$(/usr/bin/dig +time=2 +tries=1 @"$_alsrv" "$_aldom" A 2>/dev/null \
                               | /usr/bin/awk '/Query time:/{print $4; exit}')
                        case "$_alq" in ''|*[!0-9]*) : ;; *) _aldns=$_alq ;; esac
                    fi
                    # 2) IP + TLS: 走系统解析(真实 App 的路径)，量 TCP 建连与握手
                    _alp=$(/usr/bin/curl --noproxy '*' -s -o /dev/null --max-time 8 \
                           -w '%{http_code}|%{remote_ip}|%{time_namelookup}|%{time_connect}|%{time_appconnect}' \
                           "https://$_aldom/" 2>/dev/null)
                    _alp=${_alp:-000||0|0|0}
                    _alip=$(printf '%s' "$_alp" | /usr/bin/awk -F'|' '{print $2}')
                    # 3) IP 延迟: 先试 ICMP 往返(国内 IP 通)；国外走隧道禁 ping 时, 用 TLS 握手
                    #    时长代替(标 *)。隧道下 TCP 建连由本地协议栈应答, 恒 ~0ms 不可信。
                    _alrtt=-1
                    if [ -n "$_alip" ] && [ "$_alip" != "-" ]; then
                        _alrtt=$(/sbin/ping -c 2 -t 3 "$_alip" 2>/dev/null \
                                 | /usr/bin/awk '/round-trip/{split($0,a,"= "); split(a[2],b,"/"); print int(b[2]+0.5); exit}')
                        case "$_alrtt" in ''|*[!0-9]*) _alrtt=-1 ;; esac
                    fi
                    _alpsrc="icmp"; [ "$_alrtt" -lt 0 ] && _alpsrc="tls"
                    printf '%s' "$_alp" | /usr/bin/awk -F'|' \
                        -v t="$_alnow" -v n="$_alname" -v d="$_aldom" -v dns="$_aldns" \
                        -v rtt="$_alrtt" -v src="$_alpsrc" '
                        {
                            code=$1; ip=$2; nl=$3+0; c=$4+0; a=$5+0;
                            ipms=int((c-nl)*1000+0.5);
                            tms=(a>0)?int((a-c)*1000+0.5):-1;
                            if (ipms < 0) ipms=-1;
                            if (ip == "") ip = "-";
                            # ip_ms: 有 ICMP 用 ICMP; 否则用 TLS 握手当往返代理并标 src=tls
                            ipp = rtt;
                            if (ipp < 0) { ipp = tms; src = "tls" } else { src = "icmp" }
                            printf "%s %s %s %s %s %s %s %s %s %s\n", t, n, d, ip, code, dns, ipp, tms, int(nl*1000+0.5), src
                        }' >> "$_alout"
                ) &
            done
            wait
            _alfinal="${_altmp}.txt"
            /bin/cat "$_altmp".[0-9][0-9] > "$_alfinal" 2>/dev/null
            /bin/rm -f "$_altmp".[0-9][0-9] "$_altmp" 2>/dev/null
            if [ -s "$_alfinal" ]; then
                /bin/chmod 644 "$_alfinal" 2>/dev/null
                /bin/mv -f "$_alfinal" "$APP_LATENCY_STATE" 2>/dev/null || /bin/rm -f "$_alfinal"
                /bin/chmod 644 "$APP_LATENCY_STATE" 2>/dev/null
            else
                /bin/rm -f "$_alfinal"
            fi
        fi
    fi
fi

# ---- 收集各应用的远程 IP ----
# [v6] 用 pgrep -f 拿 PID 再用 lsof -p, 中文进程名(lsof -c 会失效)
DYN_IPS=""
IFS='|' read -r -a APP_LIST <<< "$DYNAMIC_APPS"
for app in "${APP_LIST[@]}"; do
    [ -z "$app" ] && continue
    PIDS=$(/usr/bin/pgrep -f -- "$app" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
    [ -z "$PIDS" ] && continue
        for ip in $(/usr/sbin/lsof -nP -i -a -p "$PIDS" -F pn 2>/dev/null \
                     | awk '/^n/ && /->/ {sub(/^n/,""); split($0,p,"->"); split(p[2],q,":"); print q[1]}' \
                     | sort -u | head -"$MAX_IPS_PER_APP"); do
            is_public "$ip" && DYN_IPS="$DYN_IPS $ip"
        done
done

# 一次性批量解析所有域名(单次 dig 进程, 避免几十次超时叠加)
for ip in $(/usr/bin/dig +short +time=1 +tries=1 $DYNAMIC_DOMAINS 2>/dev/null \
             | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u); do
    is_public "$ip" && DYN_IPS="$DYN_IPS $ip"
done

# ---- [v9] 直连池: 只增不减 ----
# 只要某个 IP 曾被观察到(进程的连接 或 域名解析结果), 就永久留在池里并保持直连路由。
# 超过 POOL_TTL 没再出现才剔除, 上限 POOL_MAX 条。
# 这样"已经直连的 IP 永远不动", 新发现的只做追加。
NOW_TS=$(date +%s)
CUR=$(echo $DYN_IPS | tr ' ' '\n' | sort -u)

{
    {
        cat "$POOL" 2>/dev/null
        for ip in $CUR; do
            [ -n "$ip" ] && echo "$ip $NOW_TS"
        done
    } | awk -v now="$NOW_TS" -v ttl="$POOL_TTL" '
            { if (!($1 in seen) || $2 > seen[$1]) seen[$1] = $2 }
            END { for (k in seen) if (now - seen[k] <= ttl) print k, seen[k] }' \
      | sort -k2,2nr | head -"$POOL_MAX" > "$POOL.new" && mv "$POOL.new" "$POOL"
} 2>/dev/null

# ---- [v10.4] Apple 更新 CDN: 选出首选合法 IPv4 + 汇总直连 IP 列表 ----
APPLE_ROUTE_IPS=""
APPLE_PIN_IP=""
if [ "$ENABLE_APPLE_CDN_DIRECT" = "1" ]; then
    for _ip in $APPLE_CDN_IPS; do
        case "$_ip" in
            [0-9]*.[0-9]*.[0-9]*.[0-9]*)
                case "$_ip" in *[!0-9.]*) continue ;; esac
                [ -z "$APPLE_PIN_IP" ] && APPLE_PIN_IP="$_ip"
                APPLE_ROUTE_IPS="$APPLE_ROUTE_IPS $_ip"
                ;;
        esac
    done
fi

# ---- 维护主机直连路由: 固定目标 + Apple CDN 快节点 + 整个池 ----
# 已经是直连的(check 到 en0)直接跳过, 绝不删改
for T in $TARGETS $APPLE_ROUTE_IPS $(awk '{print $1}' "$POOL" 2>/dev/null); do
    CUR_GW=$(/sbin/route -n get "$T" 2>/dev/null | awk '/gateway:/{print $2}')
    CUR_IF=$(/sbin/route -n get "$T" 2>/dev/null | awk '/interface:/{print $2}')
    if [ "$CUR_GW" != "$GW" ] || [ "$CUR_IF" != "$IFACE" ]; then
        /sbin/route -n delete -host "$T" >/dev/null 2>&1
        /sbin/route -n add -host "$T" "$GW" >/dev/null 2>&1
    fi
done

# [v10.5] 清理指向"当前物理接口上非当前网关的旧私网网关"(如切网后残留的 192.168.50.1)的 host 路由
# 只动 10.* / 192.168.* 私网网关的 /32 且接口等于当前物理接口的条目, 公网网关或隧道路由绝不碰。
STALE_H=$(/usr/sbin/netstat -rn -f inet 2>/dev/null \
    | /usr/bin/awk -v ifc="$IFACE" -v gw="$GW" \
        '$3 ~ /H/ && $4 == ifc && $2 != gw && ($2 ~ /^10\./ || $2 ~ /^192\.168\./) { print $1 }')
for _sh in $STALE_H; do
    /sbin/route -n delete -host "$_sh" >/dev/null 2>&1 \
        && log "清理旧网关残留 host 路由: $_sh (原指向非当前私网网关)"
done

# ---- [v10.4] Apple 更新 CDN: 维护 /etc/hosts 受管块 ----
# 只写首选 IP(第 1 个), 避免同域名多 IP 被系统轮换到次快节点。
# 仅内容变化才写回并刷新 DNS 缓存, 平时每 60 秒跑一遍零副作用。
# 关闭开关(ENABLE_APPLE_CDN_DIRECT=0)时只删受管块、绝不动用户自己的 hosts 行。
HOSTS_B="# >>> DirectStatus Apple CDN >>>"
HOSTS_E="# <<< DirectStatus Apple CDN <<<"
if [ -w /etc/hosts ]; then
    TMP_H=$(/usr/bin/mktemp /tmp/directstatus-hosts.XXXXXX)
    awk -v b="$HOSTS_B" -v e="$HOSTS_E" '
        $0 == b { skip=1; next }
        $0 == e { skip=0; next }
        skip { next }
        { lines[NR] = $0 }
        END {
            last = 0
            for (i = 1; i <= NR; i++) if (lines[i] !~ /^[[:space:]]*$/) last = i
            for (i = 1; i <= last; i++) print lines[i]
        }' /etc/hosts > "$TMP_H"
    if [ -n "$APPLE_PIN_IP" ]; then
        [ -s "$TMP_H" ] && printf '\n' >> "$TMP_H"
        printf '%s\n' "$HOSTS_B" >> "$TMP_H"
        for _dom in $APPLE_CDN_HOSTS; do
            printf '%s\t%s\n' "$APPLE_PIN_IP" "$_dom" >> "$TMP_H"
        done
        printf '%s\n' "$HOSTS_E" >> "$TMP_H"
    fi
    if ! cmp -s "$TMP_H" /etc/hosts; then
        cat "$TMP_H" > /etc/hosts
        /usr/bin/dscacheutil -flushcache 2>/dev/null
        /usr/bin/killall -HUP mDNSResponder 2>/dev/null
        log "Apple CDN: 更新 /etc/hosts 锁定 ${APPLE_PIN_IP:-已移除} ($APPLE_CDN_HOSTS)"
    fi
    rm -f "$TMP_H"
fi

# 给菜单栏写状态(键值对一行一项, 空格分隔的列表值无歧义)
{
    echo "ts=$(date +%s)"
    [ "$ENABLE_APPLE_CDN_DIRECT" = "1" ] && echo "enabled=1" || echo "enabled=0"
    echo "pin_ip=${APPLE_PIN_IP:--}"
    echo "domains=$APPLE_CDN_HOSTS"
    echo "ips=$(echo $APPLE_ROUTE_IPS | sed 's/^ *//')"
} > "$APPLE_CDN_STATE.tmp" 2>/dev/null && mv "$APPLE_CDN_STATE.tmp" "$APPLE_CDN_STATE" 2>/dev/null

# ---- 维护网段级直连路由 ----
# [v9.3] 支持外置全量清单: 把整段中国 IP 空间做成路由, 不再靠手写枚举。
#   清单在 /usr/local/etc/china-nets.txt, 由 router/update-nets.sh 生成。
#   不存在时退回内置 STATIC_NETS（离线/首次安装也能跑）。
if [ -n "${STATIC_NETS_FILE:-}" ] && [ -s "$STATIC_NETS_FILE" ]; then
    NETS_EFFECTIVE=$(/usr/bin/tr -s ' \t\r' '\n' < "$STATIC_NETS_FILE" \
        | /usr/bin/grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$')
    NETS_SRC="外置清单 $(echo "$NETS_EFFECTIVE" | /usr/bin/wc -l | /usr/bin/tr -d ' ') 段"
else
    NETS_EFFECTIVE="$STATIC_NETS"
    NETS_SRC="内置 $(echo $STATIC_NETS | /usr/bin/wc -w | /usr/bin/tr -d ' ') 段"
fi

# 一次性算出"缺哪些", 而不是每个网段起一次 grep（1700+ 段时差两个数量级）
TMP_NETS=$(/usr/bin/mktemp /tmp/directstatus-nets.XXXXXX)
printf '%s\n' $NETS_EFFECTIVE > "$TMP_NETS"
MISSING=$(/usr/sbin/netstat -rn -f inet 2>/dev/null \
    | /usr/bin/awk -v g="$GW" -v reqfile="$TMP_NETS" '
        function canon(ip, len,   o, n) {
            n = split(ip, o, "."); while (n < 4) { o[++n] = 0 }
            if (len == "") {
                if (o[1] < 128) len = 8
                else if (o[1] < 192) len = 16
                else if (o[1] < 224) len = 24
                else len = 32
            }
            if (len <= 8)       { o[2] = 0; o[3] = 0; o[4] = 0 }
            else if (len <= 16) { o[3] = 0; o[4] = 0 }
            else if (len <= 24) { o[4] = 0 }
            return sprintf("%d.%d.%d.%d/%d", o[1], o[2], o[3], o[4], len)
        }
        BEGIN { while ((getline l < reqfile) > 0) { split(l, p, "/"); R[canon(p[1], p[2])] = 1 } }
        $1 ~ /^[0-9]/ && $2 == g && $3 !~ /H/ { split($1, p, "/"); H[canon(p[1], p[2])] = 1 }
        END { for (k in R) if (!(k in H)) print k }
    ')
rm -f "$TMP_NETS"

# grep -c 在"一行都没匹配到"时会输出 0 并返回 1, 再加上 `|| echo 0` 就变成 "0\n0",
# 后面 [ "$MISS_N" -gt 0 ] 直接报 integer expression expected —— 不能加兜底 echo
MISS_N=$(printf '%s\n' "$MISSING" | /usr/bin/grep -c . 2>/dev/null)
[ -z "$MISS_N" ] && MISS_N=0
ADDED_N=0
if [ "$MISS_N" -gt 0 ]; then
    for N in $MISSING; do
        /sbin/route -n delete -net "$N" >/dev/null 2>&1
        if /sbin/route -n add -net "$N" "$GW" >/dev/null 2>&1; then
            ADDED_N=$((ADDED_N + 1))
        else
            err=$(/sbin/route -n add -net "$N" "$GW" 2>&1 | head -1)
            log "失败: 网段 $N -> $GW  ($err)"
        fi
    done
    log "按$NETS_SRC 补了 $ADDED_N 个网段路由"
else
    log "网段路由齐全（${NETS_SRC}）"
fi

# ============================================================================
# [v9] 自动愈合: 目标 —— "应该直连的应用出现在隧道里" = 黄色感叹号 -> 自动变全绿
#   A. 发现"本地地址在隧道网段(100.64.x)"的连接
#      -> 立刻给对端补 host 直连路由(影响后续所有新连接, 秒级生效)
#   B. 把见过的这类 IP 记下来, 同一 /16 出现 >=2 个不同 IP 就整段拉直
#      (CDN 是轮询池, 逐个 IP 学永远追不上, 必须按段收敛)
#   C. 老 socket 无法迁移, 只能重启应用。但只在"这条连接没救了"时才重启:
#      在隧道里 >= AUTO_RESTART_AFTER 秒, 且满足下面任一条
#        · 读写字节数已经静止 >= ZOMBIE_IDLE 秒   (僵尸: 一个字节都不动)
#        · 平均吞吐 < MIN_RATE 字节/秒            (龟速: 心跳级连接, 等不到零流量)
#      正在传图的连接吞吐远高于 MIN_RATE -> 永远不会被误杀。
#      冷却: 同一个 socket 按 AUTO_RESTART_COOLDOWN, 换了新 socket 只受
#      AUTO_RESTART_MIN_GAP 约束(否则一次重启后换了节点就再也救不了)
#   (开关项定义在文件顶部, 可被 /usr/local/etc/directstatus.conf 覆盖)
# ============================================================================
HEAL_STATE=/var/run/directstatus-heal.state
HEAL_LAST=/var/run/directstatus-heal.last
SEEN_STATE=/var/run/directstatus-seen.state
LEARNED_NETS=/var/run/directstatus-nets.state
NET_SNAP=/var/run/directstatus-net.snap   # netstat -anv 一次性快照, 避免逐条连接反复抓

# 输出每行 "app ip lport rport": 本地地址落在隧道网段的连接
# 用 lsof -F pn 而不是 awk 切列, 因为中文进程名含空格会把列号顶乱
collect_tun_links() {
    IFS='|' read -r -a _apps <<< "$DYNAMIC_APPS"
    for _a in "${_apps[@]}"; do
        [ -z "$_a" ] && continue
        _p=$(/usr/bin/pgrep -f -- "$_a" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
        [ -z "$_p" ] && continue
        /usr/sbin/lsof -nP -i -a -p "$_p" -F pn 2>/dev/null \
            | awk -v a="$_a" '
                  /^p/ { pid=substr($0, 2); next }
                  /^n/ && /->/ {
                      sub(/^n/, "");
                      split($0, p, "->");
                      if (p[1] ~ /^100\.64\./) {
                          lp = p[1];
                          sub(/.*:/, "", lp);
                          split(p[2], r, ":");
                          print a, r[1], lp, r[2], pid
                      }
                  }'
    done
}

# 取某条连接的累计字节数, 输出 "rx tx"; 查不到则输出空
# netstat -anv 的列: $4=本地 ip.port  $5=对端 ip.port  $7=rxbytes  $8=txbytes
# 注意 macOS 的 ip 和 port 之间是 "." 不是 ":", 端口取最后一段
# 连接用 (本地端口, 对端端口) 定位 —— 同一时刻不会有两个 socket 撞同一对端口
conn_bytes() {
    [ -s "$NET_SNAP" ] || return 0
    awk -v lp="$1" -v rp="$2" '
        {
            n = split($4, a, "."); if (a[n] != lp) next
            m = split($5, b, "."); if (b[m] != rp) next
            print $7, $8; exit
        }' "$NET_SNAP" 2>/dev/null
}

# 以桌面用户身份重启应用(root 直接 open 会让应用以 root 运行, 绝对不行)
restart_app_as_user() {
    local app="$1" cuid cuser
    cuid=$(/usr/bin/stat -f%u /dev/console 2>/dev/null)
    cuser=$(/usr/bin/stat -f%Su /dev/console 2>/dev/null)
    [ -z "$cuid" ] && return 1
    [ "$cuser" = "root" ] && return 1
    /usr/bin/pkill -x -- "$app" >/dev/null 2>&1 \
        || /usr/bin/pkill -f -- "$app" >/dev/null 2>&1
    sleep 2
    case "$app" in
        WeChat) /bin/launchctl asuser "$cuid" /usr/bin/open -a WeChat >/dev/null 2>&1 ;;
        ToDesk) /bin/launchctl asuser "$cuid" /usr/bin/open -a ToDesk >/dev/null 2>&1 ;;
        红果)   /bin/launchctl asuser "$cuid" /usr/bin/open -a "红果 · 个人版" >/dev/null 2>&1 ;;
        *)      return 1 ;;
    esac
}

TMP_LINKS=$(mktemp 2>/dev/null || echo "/tmp/ds-links.$$")
collect_tun_links | sort -u > "$TMP_LINKS"

if [ -s "$TMP_LINKS" ]; then
    NOW=$(date +%s)

    # --- A. 立刻补直连路由 ---
    while IFS=' ' read -r app ip _lport _rport _pid; do
        [ -z "$ip" ] && continue
        is_public "$ip" || continue
        skip_heal "$ip" && continue
        peer_route=$(/sbin/route -nv get "$ip" 2>/dev/null)
        if ! route_matches "$peer_route"; then
            /sbin/route -n delete -host "$ip" >/dev/null 2>&1
            /sbin/route -n add -host "$ip" "$GW" -ifa "$SOURCE_IP" >/dev/null 2>&1 \
                && heal_log "补直连: $ip -> $GW (来自 $app 的隧道连接)"
        fi
    done < "$TMP_LINKS"

    # --- B. 按 /16 收敛 ---
    if [ "$AUTO_LEARN_NET" = "1" ]; then
        {
            awk '{print $2}' "$TMP_LINKS" >> "$SEEN_STATE" 2>/dev/null
            sort -u "$SEEN_STATE" 2>/dev/null | tail -500 > "$SEEN_STATE.new" && mv "$SEEN_STATE.new" "$SEEN_STATE"
        } 2>/dev/null
        NEWNETS=$(awk '{split($1,o,"."); print o[1]"."o[2]".0.0/16"}' "$SEEN_STATE" 2>/dev/null \
                  | sort | uniq -c | awk '$1 >= 2 {print $2}')
        for n in $NEWNETS; do
            # 例外白名单命中整段(如 HEAL_SKIP 里有 1.2.3. 时 1.2.0.0/16 也跳过)
            ab="${n%.0.0/16}."
            skip_heal_net "$ab" && continue
            if [ -f "$LEARNED_NETS" ] && grep -qxF -- "$n" "$LEARNED_NETS" 2>/dev/null; then
                :
            else
                echo "$n" >> "$LEARNED_NETS" 2>/dev/null
            fi
            key=$(canon "$n")
            if /usr/sbin/netstat -rn -f inet 2>/dev/null \
                | awk -v g="$GW" '$1 ~ /^[0-9]/ && $2 == g && $3 !~ /H/ {print $1}' \
                | while IFS= read -r d; do canon "$d"; done | grep -qxF -- "$key"; then
                continue
            fi
            /sbin/route -n delete -net "$n" >/dev/null 2>&1
            /sbin/route -n add -net "$n" "$GW" >/dev/null 2>&1 \
                && heal_log "拉直网段 $n (同一 /16 出现过多个隧道连接)"
        done
    fi

    # --- C. 该直连的还赖在隧道里 -> 重启应用 (正在传数据的连接绝不动) ---
    # 需要写 /var/run 里的状态, 非 root 直接跳过(也避免手动试跑时刷错误)
    if [ "$AUTO_RESTART" = "1" ] && [ -w /var/run ]; then
        { /usr/sbin/netstat -anv -p tcp 2>/dev/null | tail -n +3 > "$NET_SNAP"; } 2>/dev/null
        : > "$HEAL_STATE.new" 2>/dev/null
        MANUAL_DONE_APPS=""
        MANUAL_TOUCHED=0
        while IFS=' ' read -r app ip lport rport pid; do
            [ -z "$rport" ] && continue
            is_public "$ip" || continue
            skip_heal "$ip" && continue

            # [v10.5] 手动「立即刷新」: 不等 300s 闲置阈值, 直接重连仍绑在隧道上的应用
            if [ "$MANUAL_REFRESH" = "1" ]; then
                case " $MANUAL_DONE_APPS " in *" $app "*) continue ;; esac
                _mlts=$(awk -v a="$app" '$1 == a {print $3; exit}' "$HEAL_LAST" 2>/dev/null)
                if [ -n "$_mlts" ] && [ $((NOW - _mlts)) -lt "$MANUAL_RESTART_COOLDOWN" ]; then
                    continue
                fi
                MANUAL_DONE_APPS="$MANUAL_DONE_APPS $app"
                MANUAL_TOUCHED=$((MANUAL_TOUCHED + 1))
                # 收集持隧道源连接的 PID(含 root 后台服务如 ToDesk_Service), 界面重开后一并结束
                _kp=$(awk -v a="$app" '$1 == a && $5 ~ /^[0-9]+$/ {print $5}' "$TMP_LINKS" 2>/dev/null | sort -u)
                if restart_app_as_user "$app"; then
                    for _p in $_kp; do
                        /bin/kill -0 "$_p" 2>/dev/null && /bin/kill -TERM "$_p" 2>/dev/null
                    done
                    heal_log "手动刷新重连 $app (清理绑在隧道上的旧连接)"
                    grep -v "^$app " "$HEAL_LAST" > "$HEAL_LAST.new" 2>/dev/null
                    echo "$app manual $NOW" >> "$HEAL_LAST.new"
                    mv "$HEAL_LAST.new" "$HEAL_LAST" 2>/dev/null
                fi
                continue
            fi

            cur_rx=""; cur_tx=""
            read -r cur_rx cur_tx <<< "$(conn_bytes "$lport" "$rport")"

            # 上一条记录: app ip lport rport first lastmove rx0 tx0 prx ptx
            first=""; lastmove=""; rx0=""; tx0=""; prx=""; ptx=""
            prev=$(awk -v a="$app" -v i="$ip" -v l="$lport" -v r="$rport" \
                   '$1 == a && $2 == i && $3 == l && $4 == r {print; exit}' \
                   "$HEAL_STATE" 2>/dev/null)
            if [ -n "$prev" ]; then
                read -r first lastmove rx0 tx0 prx ptx \
                    <<< "$(echo "$prev" | awk '{print $5, $6, $7, $8, $9, $10}')"
            fi

            # 采样时连接已经消失 -> 什么都不做(下一轮它自己就不在清单里了)
            if [ -z "$cur_rx$cur_tx" ]; then
                [ -n "$prx$ptx" ] && echo "$app $ip $lport $rport ${first:-$NOW} ${lastmove:-$NOW} $rx0 $tx0 $prx $ptx" \
                    >> "$HEAL_STATE.new"
                continue
            fi

            [ -z "$first" ] && first=$NOW
            [ -z "$lastmove" ] && lastmove=$NOW
            # 第一次见到这条连接, 记下基准字节数(算平均吞吐要用)
            if [ -z "$rx0$tx0" ]; then rx0=$cur_rx; tx0=$cur_tx; fi

            # 字节数变了 = 连接还活着, 刷新"最后活动时间"
            if [ -n "$prx$ptx" ] && { [ "$cur_rx" != "$prx" ] || [ "$cur_tx" != "$ptx" ]; }; then
                lastmove=$NOW
            fi

            echo "$app $ip $lport $rport $first $lastmove $rx0 $tx0 $cur_rx $cur_tx" \
                >> "$HEAL_STATE.new"

            stalled=$((NOW - first))
            [ "$stalled" -lt "$AUTO_RESTART_AFTER" ] && continue

            idle=$((NOW - lastmove))
            moved=$(( (cur_rx - rx0) + (cur_tx - tx0) ))
            [ "$moved" -lt 0 ] && moved=0
            [ "$stalled" -lt 1 ] && stalled=1
            rate=$((moved / stalled))

            # 判据一: 完全不动(僵尸)  判据二: 一直在动但龟速(心跳级, 走隧道毫无意义)
            # 两个都不满足 = 真在传数据, 绝不打断
            if [ "$idle" -lt "$ZOMBIE_IDLE" ] && [ "$rate" -ge "$MIN_RATE" ]; then
                continue
            fi

            # 冷却: 同一个 socket 按 COOLDOWN 算, 换了新 socket 只受硬间隔限制
            key="$ip:$lport:$rport"
            lk=""; lts=""
            read -r lk lts <<< "$(awk -v a="$app" '$1 == a {print $2, $3; exit}' "$HEAL_LAST" 2>/dev/null)"
            if [ -n "$lts" ]; then
                gap=$((NOW - lts))
                [ "$gap" -lt "$AUTO_RESTART_MIN_GAP" ] && continue
                if [ "$lk" = "$key" ] && [ "$gap" -lt "$AUTO_RESTART_COOLDOWN" ]; then
                    continue
                fi
            fi

            if restart_app_as_user "$app"; then
                if [ "$idle" -ge "$ZOMBIE_IDLE" ]; then
                    heal_log "自动重启 $app ($ip:$rport 滞留 ${stalled}s 无流量)"
                else
                    heal_log "自动重启 $app ($ip:$rport 滞留 ${stalled}s 均速 ${rate}B/s)"
                fi
                grep -v "^$app " "$HEAL_LAST" > "$HEAL_LAST.new" 2>/dev/null
                echo "$app $key $NOW" >> "$HEAL_LAST.new"
                mv "$HEAL_LAST.new" "$HEAL_LAST" 2>/dev/null
                : > "$HEAL_STATE.new"   # 重启后重新计时
                break
            fi
        done < "$TMP_LINKS"
        mv "$HEAL_STATE.new" "$HEAL_STATE" 2>/dev/null
        rm -f "$NET_SNAP" 2>/dev/null
    fi
else
    # 没有卡住的连接 -> 清掉计时, 避免下次一出现就被判定为"卡了很久"
    rm -f "$HEAL_STATE" 2>/dev/null
fi
rm -f "$TMP_LINKS" 2>/dev/null

# [v10.5] 手动刷新收尾: 刷新 DNS 缓存、写状态文件给菜单显示确认结果
if [ "$MANUAL_REFRESH" = "1" ]; then
    /usr/bin/dscacheutil -flushcache 2>/dev/null
    /usr/bin/killall -HUP mDNSResponder 2>/dev/null
    /usr/bin/touch "$REFRESH_STAMP" 2>/dev/null
    _tun_left=$(/usr/sbin/netstat -anv -p tcp 2>/dev/null \
        | /usr/bin/awk '$4 ~ /^100\.64\./ && $6 !~ /^(LISTEN|TIME_WAIT|CLOSED)$/ {c++} END {print c+0}')
    {
        echo "ts=$(date +%s)"
        echo "healed_apps=${MANUAL_TOUCHED:-0}"
        echo "tun_left=${_tun_left:-0}"
        echo "dns=${WANT_DNS:-}"
    } > /var/run/directstatus-refresh.state.tmp 2>/dev/null && mv /var/run/directstatus-refresh.state.tmp /var/run/directstatus-refresh.state 2>/dev/null
fi


# ---------- [v9.8] D. 零连接健康检查 ----------
# 自愈 A/B/C 的入口是"本地地址落在 100.64.x 的连接"。应用走直连时这条入口是空的,
# 但应用照样可能坏(界面报网络异常)。这里的判据不看路由, 只看"有没有对外连接":
#   HEALTH_APPS 里的应用, 正常运行必然维持一条到服务器的长连接。
#   连续 HEALTH_GRACE 秒一条都没有 -> 一定是坏的 -> 以桌面用户身份重启。
# 保护: 只在该应用的 GUI 进程真的开着时才管(用户主动退出就不重启)。
if [ -n "${HEALTH_APPS:-}" ]; then
    HEALTH_STATE=/var/run/directstatus-health.state
    [ -w /var/run ] || HEALTH_STATE=/tmp/directstatus-health.state
    touch "$HEALTH_STATE" 2>/dev/null
    HN=$(date +%s)
    for _ha in $HEALTH_APPS; do
        [ -z "$_ha" ] && continue
        if ! /usr/bin/pgrep -x "$_ha" >/dev/null 2>&1; then
            /usr/bin/grep -v "^${_ha} " "$HEALTH_STATE" > "${HEALTH_STATE}.n" 2>/dev/null
            mv "${HEALTH_STATE}.n" "$HEALTH_STATE" 2>/dev/null
            continue
        fi
        _hp=$(/usr/bin/pgrep -f -- "$_ha" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
        _hn=$(/usr/sbin/lsof -nP -i -a -p "$_hp" -F pn 2>/dev/null \
              | awk '/^n/ && /->/ {sub(/^n/,""); if ($0 !~ /^127\.0\.0\.1->/) c++} END{print c+0}')
        if [ "${_hn:-0}" -gt 0 ]; then
            /usr/bin/grep -v "^${_ha} " "$HEALTH_STATE" > "${HEALTH_STATE}.n" 2>/dev/null
            mv "${HEALTH_STATE}.n" "$HEALTH_STATE" 2>/dev/null
            continue
        fi
        _since=$(awk -v a="$_ha" '$1==a{print $2; exit}' "$HEALTH_STATE" 2>/dev/null)
        if [ -z "$_since" ]; then
            echo "$_ha $HN" >> "$HEALTH_STATE"
            continue
        fi
        _zero=$((HN - _since))
        [ "$_zero" -lt "$HEALTH_GRACE" ] && continue
        _lts=$(awk -v a="$_ha" '$1==a{print $3; exit}' "$HEAL_LAST" 2>/dev/null)
        if [ -n "$_lts" ] && [ $((HN - _lts)) -lt "$HEALTH_RESTART_GAP" ]; then
            continue
        fi
        if restart_app_as_user "$_ha"; then
            heal_log "自动重启 ${_ha}（连续 ${_zero}s 没有任何对外连接）"
            /usr/bin/grep -v "^${_ha} " "$HEAL_LAST" > "${HEAL_LAST}.n" 2>/dev/null
            echo "$_ha zero-conn $HN" >> "${HEAL_LAST}.n"
            mv "${HEAL_LAST}.n" "$HEAL_LAST" 2>/dev/null
            /usr/bin/grep -v "^${_ha} " "$HEALTH_STATE" > "${HEALTH_STATE}.n" 2>/dev/null
            echo "$_ha $HN" >> "${HEALTH_STATE}.n"
            mv "${HEALTH_STATE}.n" "$HEALTH_STATE" 2>/dev/null
        fi
    done
fi

exit 0
