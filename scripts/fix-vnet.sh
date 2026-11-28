#!/bin/bash
# 맥북에서 실행: 호스트 3대에 NetworkManager 설정을 넣고 VM 랜카드(vnet*)를 br0에 다시 연결한다.
# 호스트마다 sudo 비밀번호를 한 번씩 묻는다.
# 사용법: bash scripts/fix-vnet.sh [호스트...]   (기본: laptop2 laptop1 desktop — ~/.ssh/config 이름)
set -u
cd "$(dirname "$0")/.."
HOSTS=${*:-laptop2 laptop1 desktop}

for h in $HOSTS; do
  printf '\n===== %s =====\n' "$h"
  scp -q hosts/no-auto-default.conf hosts/unmanaged-vnet.conf "$h":/tmp/ || { echo "$h 파일 복사 실패"; continue; }
  ssh -t "$h" '
    set -e
    sudo cp /tmp/no-auto-default.conf /tmp/unmanaged-vnet.conf /etc/NetworkManager/conf.d/
    sudo nmcli general reload conf
    sleep 2
    # 설정을 다시 읽는 동안 떨어질 수 있으니 VM 랜카드를 모두 br0에 다시 붙인다
    for i in $(ls /sys/class/net | grep "^vnet"); do sudo ip link set "$i" master br0; done
    echo "-- br0에 연결된 포트"; bridge link
    echo "-- NM 상태 (vnet은 unmanaged여야 함)"; nmcli -t -f DEVICE,STATE device | grep -E "^(vnet|br0)"
  '
done
