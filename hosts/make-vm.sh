#!/bin/bash
# KVM VM 생성 (Ubuntu 24.04 클라우드 이미지 + cloud-init)
# 사용법: sudo VM_PW=비밀번호 bash make-vm.sh 이름 IP vCPU RAM(GB) 디스크(GB)
# 예시:   sudo VM_PW=secret bash make-vm.sh cp1 192.168.1.11 4 8 40
# 전제:   /var/lib/libvirt/images/noble-base.img, br0, ~/.ssh/id_ed25519.pub
set -euo pipefail
NAME=$1; IP=$2; CPU=$3; RAM=$4; DISK=$5
VM_PW=${VM_PW:-changeme}                       # VM ubuntu 계정 비밀번호 (환경 변수로 지정)
DIR=/var/lib/libvirt/images
BASE=$DIR/noble-base.img
KEY=$(cat /home/$SUDO_USER/.ssh/id_ed25519.pub)
WORK=$(mktemp -d)

# user-data: 이름, SSH 키, 비밀번호, /etc/hosts
cat > $WORK/user-data <<EOT
#cloud-config
hostname: $NAME
ssh_authorized_keys:
  - $KEY
ssh_pwauth: true
chpasswd:
  expire: false
  users:
    - {name: ubuntu, password: $VM_PW, type: text}
write_files:
  - path: /etc/hosts
    append: true
    content: |
      192.168.1.10 k8s-api
      192.168.1.11 cp1
      192.168.1.12 cp2
      192.168.1.13 cp3
      192.168.1.21 w1
      192.168.1.22 w2
      192.168.1.23 w3
EOT

cat > $WORK/meta-data <<EOT
instance-id: $NAME
local-hostname: $NAME
EOT

# network-config: 고정 IP, 게이트웨이, DNS
cat > $WORK/network-config <<EOT
version: 2
ethernets:
  nic0:
    match: {name: "en*"}
    addresses: [$IP/24]
    routes: [{to: default, via: 192.168.1.1}]
    nameservers: {addresses: [192.168.1.1, 8.8.8.8]}
EOT

# seed ISO + 원본을 공유하는 qcow2 디스크 + VM 생성(br0 연결, 자동 시작)
cloud-localds -N $WORK/network-config $DIR/$NAME-seed.iso $WORK/user-data $WORK/meta-data
qemu-img create -f qcow2 -F qcow2 -b $BASE $DIR/$NAME.qcow2 ${DISK}G
virt-install --name $NAME --vcpus $CPU --memory $((RAM*1024)) --cpu host-passthrough \
  --disk path=$DIR/$NAME.qcow2,format=qcow2,bus=virtio \
  --disk path=$DIR/$NAME-seed.iso,device=cdrom \
  --network bridge=br0,model=virtio \
  --os-variant ubuntu22.04 --import --graphics none --noautoconsole --autostart
rm -rf $WORK
echo "$NAME 생성 완료 → 1분 뒤 ssh ubuntu@$IP"
