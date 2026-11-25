#!/bin/bash
# 쿠버네티스 노드 공통 준비 (VM 6대 모두)
# 사용법: sudo bash prep-node.sh
set -euo pipefail
K8S=v1.36

# [1] swap 끄기: kubelet은 swap이 켜져 있으면 기본 설정에서 시작하지 않음
swapoff -a; sed -i '/ swap / s/^/#/' /etc/fstab

# [2] 커널 모듈·sysctl: 브리지 트래픽이 iptables를 거치게, 패킷 전달 허용
printf 'overlay\nbr_netfilter\n' > /etc/modules-load.d/k8s.conf
modprobe overlay; modprobe br_netfilter
cat > /etc/sysctl.d/k8s.conf <<EOT
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOT
sysctl --system >/dev/null

# [3] 저장소 등록: containerd(Docker 저장소, 2.x), 쿠버네티스(pkgs.k8s.io)
apt-get update -q && apt-get install -y -q ca-certificates curl gpg
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
echo "deb [signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" \
  > /etc/apt/sources.list.d/docker.list
curl -fsSL https://pkgs.k8s.io/core:/stable:/$K8S/deb/Release.key | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] https://pkgs.k8s.io/core:/stable:/$K8S/deb/ /" \
  > /etc/apt/sources.list.d/kubernetes.list

# [4] 설치 후 버전 고정
apt-get update -q
apt-get install -y -q containerd.io kubelet kubeadm kubectl
apt-mark hold containerd.io kubelet kubeadm kubectl

# [5] containerd: systemd cgroup 사용 (kubelet과 맞춤)
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl restart containerd
systemctl enable --now kubelet

echo "== $(hostname) 완료 | kubeadm $(kubeadm version -o short) | $(containerd --version | awk '{print $3}') | SystemdCgroup=$(grep -c 'SystemdCgroup = true' /etc/containerd/config.toml)"
