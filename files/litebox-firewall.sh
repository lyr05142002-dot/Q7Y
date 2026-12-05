#!/bin/sh
# LiteBox 防火墙加速层（fw3 / iptables），由 init 脚本和 fw3 的 include 调用。
#
#   1. 国内 IP 不进内核：mangle 表给去往国内 IP 的包打标记，策略路由（优先级在内核的 TUN 规则之前）
#      让它们直接走 WAN，还能用上硬件加速。需要 ipset 和完整版 ip（ip-full）
#   2. TCP 用 iptables REDIRECT 交给内核的 redir-port，比经过 TUN 省 CPU；UDP 仍走 TUN
#
# 条件不满足时（没有 ipset、fw4、旧配置没有 redir-port 等）只做能做的部分，其余流量照常走 TUN，
# 和没有加速层时完全一样。当前状态写在 /tmp/litebox-fw.state，litebox doctor 会显示。
#
# 用法：litebox-firewall.sh start | stop | reload | check（不带参数 = reload，fw3 重载防火墙时调用）
#   check 只检查不改动：能完整加速时什么都不输出、返回 0；手动关了返回 2；
#   降级时返回 1，一行一个原因：「原因|pkg:要装的包」或「原因|cmd:补救命令」或「原因|」（没有补救办法）

HOME_DIR=/etc/litebox
CONF=$HOME_DIR/litebox.conf
CONFIG=$HOME_DIR/config.yaml
CN_LIST=$HOME_DIR/rules/cn_ip.list
STATE=/tmp/litebox-fw.state
SET=litebox_cn
MARK=0x20000000
PRIO=8999
FAKE_NET=198.18.0.0/16
ACCEL=1
[ -f "$CONF" ] && . "$CONF"

IPT="iptables -w"
SELF=/usr/lib/litebox/firewall.sh
LOCK=/tmp/litebox-fw.lock

# 开机时 init 脚本和防火墙重载可能同时调用本脚本，两边一起加删规则会乱，用目录锁排队。
# 持锁的进程已经不在了（比如被杀掉）就当锁失效，不会卡死
take_lock() {
	local i=0 owner
	while ! mkdir "$LOCK" 2>/dev/null; do
		owner=$(cat "$LOCK/pid" 2>/dev/null)
		if [ -n "$owner" ] && [ ! -d "/proc/$owner" ]; then
			rm -rf "$LOCK"
			continue
		fi
		i=$((i + 1))
		[ "$i" -ge 60 ] && return 1
		sleep 1
	done
	echo $$ > "$LOCK/pid"
	trap 'rm -rf "$LOCK"' EXIT
	trap 'rm -rf "$LOCK"; exit 1' INT TERM
}

core_running() {
	ubus call service list '{"name":"litebox"}' 2>/dev/null | jsonfilter -e '@.litebox.instances.*.pid' >/dev/null 2>&1
}

lan_dev() {
	local d
	d=$(ubus call network.interface.lan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)
	echo "${d:-br-lan}"
}

lan_cidr() {
	local d c
	d=$(lan_dev)
	[ -n "$d" ] || return 1
	c=$(ip -4 -o addr show dev "$d" 2>/dev/null | awk '{ print $4 }' | head -n 1)
	[ -n "$c" ] || return 1
	echo "$c"
}

# 面板控制 API（zashboard / Clash API）默认只放行本机回环和 LAN 网段，其余来源一律丢弃。
# 内核把 external-controller 绑在 0.0.0.0，原来访客网络、被入侵的 IoT 设备都能直接连；
# 面板密钥一旦泄露就是完全控制。需要从 VPN 等其他网段访问时，在 litebox.conf 里设
# PANEL_LAN_ONLY=0 再 litebox restart。
panel_guard_add() {
	local cidr
	[ "${PANEL_LAN_ONLY:-1}" = 1 ] || return 0
	[ -n "${PANEL_PORT:-}" ] || return 0
	command -v iptables >/dev/null 2>&1 || return 0
	# 拿不到 LAN 网段就不加规则，宁可维持现状，也不要把面板锁死
	cidr=$(lan_cidr) || return 0
	$IPT -N LITEBOX_PANEL 2>/dev/null
	$IPT -F LITEBOX_PANEL 2>/dev/null
	$IPT -A LITEBOX_PANEL -i lo -j RETURN
	$IPT -A LITEBOX_PANEL -s "$cidr" -j RETURN
	$IPT -A LITEBOX_PANEL -j DROP
	$IPT -I INPUT -p tcp --dport "$PANEL_PORT" -j LITEBOX_PANEL
}

panel_guard_del() {
	[ -n "${PANEL_PORT:-}" ] || return 0
	command -v iptables >/dev/null 2>&1 || return 0
	while $IPT -D INPUT -p tcp --dport "$PANEL_PORT" -j LITEBOX_PANEL 2>/dev/null; do :; done
	$IPT -F LITEBOX_PANEL 2>/dev/null
	$IPT -X LITEBOX_PANEL 2>/dev/null
}

redir_port() {
	sed -n 's/^redir-port: *\([0-9][0-9]*\).*/\1/p' "$CONFIG" 2>/dev/null | head -n 1
}

port_listening() {
	netstat -ltn 2>/dev/null | awk '{ print $4 }' | grep -q "[:.]$1\$"
}

# 删掉某个表里所有跳到指定链的规则，再清空并删除这条链
drop_chain() { # 表 内置链 自定义链
	$IPT -t "$1" -S "$2" 2>/dev/null | grep -- "-j $3\$" | sed 's/^-A /-D /' | while read -r rule; do
		# shellcheck disable=SC2086
		$IPT -t "$1" $rule 2>/dev/null
	done
	$IPT -t "$1" -F "$3" 2>/dev/null
	$IPT -t "$1" -X "$3" 2>/dev/null
}

stop() {
	panel_guard_del
	drop_chain nat PREROUTING LITEBOX_NAT
	drop_chain mangle PREROUTING LITEBOX_MARK
	while ip rule del fwmark "$MARK/$MARK" lookup main prio "$PRIO" 2>/dev/null; do :; done
	ipset destroy "$SET" 2>/dev/null
	ipset destroy "${SET}_new" 2>/dev/null
	rm -f "$STATE"
}

# 国内 IP 段装进 ipset：先填新集合再原子交换，不会出现半空的时刻
load_cn_set() {
	ipset create "$SET" hash:net family inet hashsize 1024 maxelem 65536 -exist || return 1
	ipset destroy "${SET}_new" 2>/dev/null
	{
		echo "create ${SET}_new hash:net family inet hashsize 1024 maxelem 65536"
		grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?$' "$CN_LIST" | sed "s/^/add ${SET}_new /"
	} | ipset restore -exist || { ipset destroy "${SET}_new" 2>/dev/null; return 1; }
	ipset swap "${SET}_new" "$SET" && ipset destroy "${SET}_new"
}

# conntrack 匹配与 CONNMARK 目标是否可用（决定用「按连接标记」还是退回「每包查表」）
conntrack_ok() {
	grep -qw conntrack /proc/net/ip_tables_matches 2>/dev/null &&
		grep -qw CONNMARK /proc/net/ip_tables_targets 2>/dev/null
}

bypass_ready() {
	command -v ipset >/dev/null 2>&1 || { WHY="没有 ipset"; return 1; }
	ip -V 2>/dev/null | grep -q iproute2 || { WHY="没有完整版 ip（ip-full）"; return 1; }
	[ -s "$CN_LIST" ] || { WHY="没有国内 IP 列表（旧配置，执行 litebox update --reset-config 可升级）"; return 1; }
	return 0
}

check() {
	local out=""
	[ "$ACCEL" = 0 ] && return 2
	if [ -x /sbin/fw4 ] || ! command -v iptables >/dev/null 2>&1; then
		echo "系统防火墙是 nftables（fw4），加速层只支持 fw3 / iptables|"
		return 1
	fi
	command -v ipset >/dev/null 2>&1 || out="${out}没有 ipset|pkg:ipset
"
	ip -V 2>/dev/null | grep -q iproute2 || out="${out}没有完整版 ip（ip-full）|pkg:ip-full
"
	[ -s "$CN_LIST" ] || out="${out}没有国内 IP 列表|cmd:litebox rules-update
"
	[ -n "$(redir_port)" ] || out="${out}配置里没有 redir-port（旧配置）|cmd:litebox update --reset-config
"
	[ -n "$out" ] || return 0
	printf '%s' "$out"
	return 1
}

start() {
	local dev port bypass=0 redir=0 i
	stop
	panel_guard_add
	if [ "$ACCEL" = 0 ]; then echo "off" > "$STATE"; return 0; fi
	if [ -x /sbin/fw4 ] || ! command -v iptables >/dev/null 2>&1; then
		echo "tun:这个系统用的是 nftables（fw4），加速层只支持 fw3" > "$STATE"
		return 0
	fi
	dev=$(lan_dev)

	WHY=""
	if bypass_ready && load_cn_set; then
		$IPT -t mangle -N LITEBOX_MARK
		if conntrack_ok; then
			# 只有连接的首包去查国内 IP 集合，之后靠 conntrack 还原标记。
			# 原来每个包都要查一次 ipset，大流量下载时这部分 CPU 是白烧的（发热也来自这里）
			$IPT -t mangle -A LITEBOX_MARK -m conntrack --ctstate NEW -m set --match-set "$SET" dst -j MARK --set-xmark "$MARK/$MARK"
			$IPT -t mangle -A LITEBOX_MARK -m conntrack --ctstate NEW -j CONNMARK --save-mark --nfmask "$MARK" --ctmask "$MARK"
			$IPT -t mangle -A LITEBOX_MARK -m conntrack --ctstate ESTABLISHED,RELATED -j CONNMARK --restore-mark --nfmask "$MARK" --ctmask "$MARK"
		else
			# 内核没有 conntrack/CONNMARK 模块时退回原写法，保证分流照常
			$IPT -t mangle -A LITEBOX_MARK -m set --match-set "$SET" dst -j MARK --set-xmark "$MARK/$MARK"
		fi
		$IPT -t mangle -I PREROUTING -i "$dev" -j LITEBOX_MARK
		ip rule add fwmark "$MARK/$MARK" lookup main prio "$PRIO"
		bypass=1
	elif [ -z "$WHY" ]; then
		WHY="加载国内 IP 列表失败"
	fi

	# 内核刚启动时 redir-port 可能还没开始监听，最多等 15 秒；没开就不转发，免得 TCP 被转到空端口
	port=$(redir_port)
	if [ -n "$port" ]; then
		for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
			port_listening "$port" && break
			sleep 1
		done
		if port_listening "$port"; then
			$IPT -t nat -N LITEBOX_NAT
			for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4; do
				$IPT -t nat -A LITEBOX_NAT -d "$net" -j RETURN
			done
			$IPT -t nat -A LITEBOX_NAT -m addrtype --dst-type LOCAL -j RETURN 2>/dev/null
			if [ "$bypass" = 1 ]; then
				$IPT -t nat -A LITEBOX_NAT -m set --match-set "$SET" dst -j RETURN
				$IPT -t nat -A LITEBOX_NAT -p tcp -j REDIRECT --to-ports "$port"
			else
				# 没有国内 IP 列表时，只转发 fake-ip（走代理的域名），其余照旧走 TUN 由内核判断
				$IPT -t nat -A LITEBOX_NAT -p tcp -d "$FAKE_NET" -j REDIRECT --to-ports "$port"
			fi
			$IPT -t nat -I PREROUTING -i "$dev" -p tcp -j LITEBOX_NAT
			redir=1
		fi
	fi

	{
		[ "$bypass" = 1 ] && echo "bypass:$(ipset list "$SET" 2>/dev/null | grep -c '^[0-9]')" || echo "nobypass:${WHY}"
		[ "$redir" = 1 ] && echo "redir:$port" || echo "noredir:${port:-旧配置没有 redir-port}"
	} > "$STATE"
}

case "${1:-reload}" in
	start) take_lock || exit 1; start ;;
	stop) take_lock || exit 1; stop ;;
	check) check; exit $? ;;
	reload)
		# fw3 重载会清掉自定义规则，这里按内核是否在运行重新加上；放后台（单独的进程，自己拿锁），不拖慢防火墙重载。
		# fw3 是用 sh -c ". 脚本路径" 调用的，所以这里写死路径
		if core_running; then ("$SELF" start >/dev/null 2>&1 &); else take_lock || exit 1; stop; fi ;;
	*) echo "用法：$0 start|stop|reload|check" >&2; exit 1 ;;
esac
