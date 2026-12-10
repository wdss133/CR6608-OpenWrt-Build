#!/bin/sh
#
# 由 cr6608 custom/clashoo 预置：PassWall → Clashoo 切换后的清理守护。
#
# 背景（2026-12-10 实测踩坑）：
#   停掉 PassWall 后，inet passwall 这张 nft 表不会被自动删除，
#   里面仍有 `redirect to :11400`（PassWall 的 DNS 端口）规则。
#   PassWall 一停，11400 无人监听 → 路由器出站 53 全部被劫持到空端口
#   → dnsmasq 转发失败 → 整机 DNS 超时。
#   症状：nslookup 报 "connection timed out"，但直问上游 223.5.5.5 正常；
#   同时 Clashoo 因为拿不到 DNS 而无法下载 provider → 永远起不来（死循环）。
#
# 本脚本做两件事：
#   1) 发现 inet passwall 表里还有 PSW_DNS 重定向时，删掉整张表；
#   2) Clashoo 已启用时，确保 dnsmasq 的上游不是失效的 127.0.0.1#1053。
#
# 由 Clashoo 的 cron 与开机流程调用，幂等。

PSW_TABLE="inet passwall"

# --- 1) 清理 PassWall 残留的 nft 表 ---
if nft list table "$PSW_TABLE" >/dev/null 2>&1; then
	# 只有在 Clashoo 接管、或 PassWall 进程已不在时才清理，避免误删正在使用的规则
	_psw_running=0
	pgrep -f "/tmp/etc/passwall/bin" >/dev/null 2>&1 && _psw_running=1
	_clashoo_on="$(uci -q get clashoo.config.enable 2>/dev/null)"
	if [ "$_psw_running" -eq 0 ] || [ "$_clashoo_on" = "1" ]; then
		nft delete table "$PSW_TABLE" >/dev/null 2>&1
	fi
fi

# --- 2) dnsmasq 上游健康检查 ---
# Clashoo 启用时，dnsmasq 会把 DNS 转发到 127.0.0.1#1053；
# 若 mihomo 没起来，这条转发会把所有查询送进黑洞。
_mihomo_alive=0
pgrep -f "mihomo" >/dev/null 2>&1 && _mihomo_alive=1

if [ "$_mihomo_alive" -eq 0 ]; then
	# mihomo 不在 → 临时回落到局域网网关的 DNS，避免整机 DNS 瘫痪
	if uci -q get dhcp.@dnsmasq[0].server | grep -q "127.0.0.1#1053"; then
		uci -q delete dhcp.@dnsmasq[0].server
		uci -q delete dhcp.@dnsmasq[0].noresolv
		uci -q add_list dhcp.@dnsmasq[0].server='192.168.110.1'
		uci -q commit dhcp
		/etc/init.d/dnsmasq reload >/dev/null 2>&1
	fi
fi

exit 0
