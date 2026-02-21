#!/system/bin/sh
# ============================================================
# 手机软路由脚本
# 功能：利用 Android 手机将 VPN 流量共享给局域网内其他设备。
#       手机通过 tun 接口连接 VPN，同时作为网关，将 wlan0 上
#       收到的其他设备流量通过 VPN 隧道转发出去，实现全局代理。
# 运行环境：Android（需要 root 权限 / Magisk 模块环境）
# ============================================================

# ----- 配置参数 -----
tun='tun0'   # VPN 虚拟网卡名称（由 VPN 客户端创建，如 tun0）
dev='wlan0'  # 手机物理无线网卡名称（连接局域网的接口，也可能是手机有线以太网接口（USB 共享网络时出现） eth0）
ap_dev='ap0' # 手机热点虚拟接口名称（开启 WiFi 热点时由系统创建，不同机型可能为 ap0 / wlan1 / swlan0 等）
interval=30   # 守护进程检测路由规则的间隔时间（秒）
pref=18000   # 策略路由优先级（数字越小优先级越高，此处使用较高数值以避免覆盖系统规则）
log_file=$(cd "$(dirname "$0")" && pwd)/nohup.out # 日志文件路径（cd+dirname 确保任意目录启动时路径正确，&& 确保 cd 失败时不执行 pwd）
max_log_size=10485760  # 日志文件触发清理的大小上限（10MB = 10 × 1024 × 1024 字节）

# ----- 开启内核 IP 转发 -----
# 允许手机内核在不同网络接口之间转发数据包，是实现路由器功能的基础
sysctl -w net.ipv4.ip_forward=1

# ----- 清除 iptables 转发链 -----
# 清空 filter 表的 FORWARD 链，防止旧规则干扰数据包转发
iptables -F FORWARD

# ----- 添加 NAT 伪装规则 -----
# 对从 tun0 发出的数据包做 MASQUERADE（源地址伪装），
# 将来自其他设备的数据包源地址替换为手机的 VPN IP，
# 使 VPN 服务端能正确回包。若 VPN 客户端已内置此功能可注释此行。
iptables -t nat -A POSTROUTING -o $tun -j MASQUERADE

# ----- 允许热点流量通过 FORWARD 链 -----
# 使用 iptables -L FORWARD | head -3 指令查看当前 FORWARD 链的默认策略和规则，若出现 ACCEPT 则说明默认已允许转发，此时以下两行规则可注释掉以简化配置。
# 允许从热点接口（ap_dev）进入、从 tun0 转发出去的数据包
iptables -A FORWARD -i $ap_dev -o $tun -j ACCEPT
# 允许从 tun0 返回、经热点接口送回客户端的数据包（已建立连接的回包）
iptables -A FORWARD -i $tun -o $ap_dev -m state --state RELATED,ESTABLISHED -j ACCEPT

# ----- 添加策略路由规则 -----
# 规则1：所有流量默认走 main 路由表（优先级 pref=18000），保证手机本身正常联网
ip rule add from all table main pref $pref

# 规则2：来自 wlan0（局域网其他设备）的流量，走 tun0 的路由表（优先级更高），
#         使这些设备的流量通过 VPN 隧道转发出去
ip rule add from all iif $dev table $tun pref $(expr $pref - 1)

# 规则3：来自热点接口（ap_dev）的客户端流量，同样走 tun0 的路由表
ip rule add from all iif $ap_dev table $tun pref $(expr $pref - 2)

# 用于检测策略路由规则是否存在的特征字符串
contain="from all iif $dev lookup $tun"
contain_ap="from all iif $ap_dev lookup $tun"

# ----- 守护循环：监控并恢复路由规则 -----
# 某些情况下（如网络切换、系统休眠唤醒）策略路由规则会丢失，
# 此循环每隔 $interval 秒检查一次，丢失则自动恢复。
while true ;do
    # 检查 wlan0 策略路由规则是否还在
    if [[ $(ip rule) != *$contain* ]]; then
            # 规则丢失，进一步判断物理网卡是否还处于 UP 状态
            if [[ $(ip ad|grep 'state UP') != *$dev* ]]; then
                # 物理网卡已离线（如 WiFi 断开），无需恢复，仅打印提示
                echo -e "[$(date "+%H:%M:%S")]dev has been lost."
            else
                # 物理网卡在线但规则丢失（如网络重连），重新添加策略路由规则
                ip rule add from all iif $dev table $tun pref $(expr $pref - 1)
                echo -e "[$(date "+%H:%M:%S")]network changed, reset the routing policy."
            fi
    fi
    # 检查热点接口（ap_dev）策略路由规则是否还在
    if [[ $(ip rule) != *$contain_ap* ]]; then
            if [[ $(ip ad|grep 'state UP') != *$ap_dev* ]]; then
                # 热点接口不存在（热点未开启），无需恢复
                : # no-op
            else
                # 热点接口在线但规则丢失，重新添加
                ip rule add from all iif $ap_dev table $tun pref $(expr $pref - 2)
                echo -e "[$(date "+%H:%M:%S")]hotspot routing rule lost, reset for $ap_dev."
            fi
    fi
    # ----- 清理日志文件（超过 10MB 则截断，保留最后100行）-----
    if [ -f "$log_file" ]; then
        # 获取日志文件当前大小（字节），stat 失败时回退为 0 以保证脚本不中断
        log_size=$(stat -c %s "$log_file" 2>/dev/null || echo 0)
        if [ "$log_size" -gt "$max_log_size" ]; then
            # 先将最后100行写入临时文件，再覆盖原文件
            # 使用 && 确保 tail 成功后才执行 mv，避免 tail 失败导致日志丢失
            tail -n 100 "$log_file" > "${log_file}.tmp" && mv "${log_file}.tmp" "$log_file"
            echo -e "[$(date "+%H:%M:%S")]log file exceeded 10MB, truncated to last 100 lines."
        fi
    fi
    # 等待下一次检测
    sleep $interval
done