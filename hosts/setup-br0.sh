#!/bin/bash
# 유선 랜카드를 br0(가상 스위치)에 붙이고 호스트 고정 IP 설정
# 사용법: sudo bash setup-br0.sh 랜카드 호스트IP "기존 연결 이름"
# 예시:   sudo bash setup-br0.sh eno1 192.168.1.101 "netplan-eno1"
# 원격(SSH)에서 실행해도 끝까지 진행되고, 15초 뒤 게이트웨이 ping 실패 시 원래 설정으로 복구
set -euo pipefail
IF=$1; HOST_IP=$2; OLD=$3
GW=192.168.1.1
MAC=$(cat /sys/class/net/$IF/address)          # br0 MAC을 랜카드 MAC으로 고정

systemd-run --unit=mk-br0 --collect bash -c "
nmcli con add type bridge ifname br0 con-name br0 stp no \
  ipv4.method manual ipv4.addresses $HOST_IP/24 ipv4.gateway $GW \
  ipv4.dns '$GW 8.8.8.8' ipv6.method disabled bridge.mac-address $MAC
nmcli con add type bridge-slave ifname $IF master br0 con-name br0-port
nmcli con modify '$OLD' connection.autoconnect no
nmcli con down '$OLD'; nmcli con up br0
sleep 15
if ! ping -c 3 -W 2 $GW; then
  nmcli con delete br0-port br0
  nmcli con modify '$OLD' connection.autoconnect yes
  nmcli con up '$OLD'
fi"
echo "br0 설정 시작 (SSH가 잠깐 끊길 수 있음). 30초 뒤 확인: ip -br -4 a show br0"
