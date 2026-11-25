# 네트워크 구성

공유기 내부망 `192.168.1.0/24`, 게이트웨이 `192.168.1.1`.
공유기 DHCP는 고정 IP 대역과 겹치지 않게 `.150` 이후로 둔다.

## IP 계획

| 용도 | IP |
|---|---|
| 공유기 (게이트웨이) | 192.168.1.1 |
| Kubernetes API VIP (kube-vip) | 192.168.1.10 |
| Control Plane VM | 192.168.1.11 ~ .13 |
| Worker VM | 192.168.1.21 ~ .23 |
| 물리 호스트 (br0) | 192.168.1.101 ~ .103 |
| MetalLB 서비스 IP 풀 | 192.168.1.200 ~ .220 |
| DHCP (공유기 자동 할당) | 192.168.1.150 이후 |

## 물리 호스트

| 호스트 | Tailscale 이름 | br0 IP | 유선 랜카드 | CPU / RAM / 디스크 |
|---|---|---|---|---|
| desktop | sumi-ubuntu-desktop | 192.168.1.101 | eno1 (내장) | 16코어 / 62GB / 468GB |
| laptop-1 | sumi-ubuntu-laptop-1 | 192.168.1.102 | enx00e04c6802d2 (USB) | 12코어 / 31GB / 231GB |
| laptop-2 | sumi-ubuntu-laptop-2 | 192.168.1.103 | enx00e04c681da3 (USB) | 12코어 / 31GB / 137GB |

- OS: Ubuntu 24.04.5 LTS
- 호스트 원격 접속: Tailscale + SSH
- br0 MAC은 유선 랜카드 MAC으로 고정, Wi-Fi는 사용하지 않음

## VM

| VM | IP | 호스트 | vCPU | RAM | 디스크 |
|---|---|---|---|---|---|
| cp1 | 192.168.1.11 | desktop | 4 | 8GB | 40GB |
| w1 | 192.168.1.21 | desktop | 8 | 32GB | 100GB |
| cp2 | 192.168.1.12 | laptop-1 | 4 | 8GB | 40GB |
| w2 | 192.168.1.22 | laptop-1 | 6 | 16GB | 60GB |
| cp3 | 192.168.1.13 | laptop-2 | 4 | 8GB | 40GB |
| w3 | 192.168.1.23 | laptop-2 | 6 | 16GB | 60GB |

모든 VM은 br0에 연결되어 공유기 내부망 IP를 직접 사용한다. 호스트가 달라도 VM끼리 바로 통신한다.

```
            공유기 (192.168.1.1)
     ┌───────────┼───────────┐
  desktop     laptop-1     laptop-2
  br0 .101    br0 .102     br0 .103
  ├ cp1 .11   ├ cp2 .12    ├ cp3 .13
  └ w1  .21   └ w2  .22    └ w3  .23
```
