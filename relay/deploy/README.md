# Ubuntu 单机部署

先在 Ubuntu 执行 `dpkg --print-architecture`，从 GitHub Actions 的 WebRTC branch builds 工作流下载匹配的部署包。解开下载的 ZIP，把里面的 tar.gz 上传到服务器。

- **离线包** `muxagent-offline-amd64` 或 `muxagent-offline-arm64`。内含 PostgreSQL 17 和 Relay 两个镜像，不需要访问镜像仓库，也不需要 Go。推荐用于无法拉取镜像的服务器。
- **在线包** `muxagent-docker-amd64` 或 `muxagent-docker-arm64`。体积更小，服务器需要从 Docker Hub 拉取 PostgreSQL 和 Alpine。

源代码在仓库 relay 目录，许可见 LICENSE。镜像导入仅涵盖应用和数据库。Docker、Compose、Python 3 和 Nginx 需要已安装，申请新证书仍需网络。

需要 Linux 上的 Docker Engine、Compose v2、Python 3 及宿主机 Nginx。检查 `sudo docker compose version`。没有安装时参阅 [Docker 官方 Ubuntu 安装指南](https://docs.docker.com/engine/install/ubuntu/)。以下步骤假设域名直接解析到服务器，Nginx 直接接收公网访问，18080 未占用。只需公网 TCP 443 和签发证书与跳转用的 TCP 80。保留管理用 SSH。局域网和 WebRTC 直连失败后使用 WSS 中转。服务器无需提供 UDP 服务。

## 1. 离线部署或从在线包切换

在原有 deploy 目录的上一级执行。新包保留原 Compose 项目名 muxagent、数据库卷名和配置路径。若之前用过自定义项目名，继续使用相同的项目名。已有数据时先按第 4 节备份。**不要删除 state/ 或执行 `docker compose down -v`。** 即使原先拉取 PostgreSQL 失败，已经生成的密钥也可以继续使用。

```bash
DOMAIN=relay.example.com
tar -xzf "muxagent-offline-$(dpkg --print-architecture).tar.gz"
cd deploy
sha256sum -c images.sha256 && sudo docker load -i images.tar
if [ ! -d state ]; then python3 init.py "$DOMAIN"; fi
sudo docker compose up -d --no-build --pull never --wait
sudo docker compose ps
curl -fsS http://127.0.0.1:18080/health
```

将域名改为自己的域名。校验或导入出错时先停止，核对传输完整性、磁盘空间和架构。镜像使用独立标签，导入不会修改宿主机已有的 postgres 标签。若之前修改过 compose.yaml，解压前先备份并核对修改。已配置 Nginx 和客户端时可直接运行 `python3 verify.py "$DOMAIN"`，无需重新配对。

日常重启执行 `sudo docker compose restart`。更新时导入新包中的镜像，再执行上面的启动命令。不要给离线包添加 `--build`。参考 [Docker 镜像导入](https://docs.docker.com/reference/cli/docker/image/load/) 和 [Compose 启动选项](https://docs.docker.com/reference/cli/docker/compose/up/)。

### 使用在线包时

```bash
DOMAIN=relay.example.com
tar -xzf "muxagent-docker-$(dpkg --print-architecture).tar.gz"
cd deploy
if [ ! -d state ]; then python3 init.py "$DOMAIN"; fi
sudo docker compose up -d --build --wait
curl -fsS http://127.0.0.1:18080/health
```

预期两个容器均为 healthy，本机检查返回 {"status":"ok"}。数据库容器关闭网络，通过共享 Unix socket 与 Relay 通信。PostgreSQL 使用独立数据卷，首次启动创建普通应用角色和业务库，Relay 自动建表。宿主机的 MySQL 不参与。Relay 通过 Linux host 网络只监听 127.0.0.1:18080，且只信任本机反向代理。单台实例运行，勿水平扩容。

## 2. Nginx 和证书

先安装公共的代理片段。与已有的同名配置冲突时先备份。

```bash
sudo install -D -m 0644 nginx-locations.conf /etc/nginx/snippets/muxagent-relay.conf
```

**已有对应域名的 HTTPS 站点** 时，在它的 HTTPS server 块内加入这一行，确认 /ws 和 /v1/ 没有被其他应用使用。

```nginx
include /etc/nginx/snippets/muxagent-relay.conf;
```

**使用全新子域名** 时，先签发证书并安装独立站点。已安装 Certbot 就沿用原来的安装方式。已有证书时跳过签发并核对 state/nginx-site.conf 内的证书路径。若服务器禁用 IPv6，移除其中两行 [::] 监听。

```bash
sudo apt update
sudo apt install -y certbot python3-certbot-nginx
sudo certbot certonly --nginx --cert-name "$DOMAIN" -d "$DOMAIN" --deploy-hook 'systemctl reload nginx'
sudo install -m 0644 state/nginx-site.conf /etc/nginx/sites-available/muxagent-relay.conf
sudo ln -s /etc/nginx/sites-available/muxagent-relay.conf /etc/nginx/sites-enabled/muxagent-relay.conf
```

两种方式选一种。最后测试配置并重载。

```bash
sudo nginx -t && sudo systemctl reload nginx
python3 verify.py "$DOMAIN"
```

自检依次检查 /v1/auth/check 的预期 400 无效 ID 响应和 /ws 的 101 升级响应。公网 /health 默认不转发。若主机无法访问自己的公网域名，可从另一台有 Python 3 的电脑运行 verify.py。出现 403 时核对 X-Forwarded-Proto 与可信代理，502 时检查 Relay 容器和本机端口。若前面还有 CDN，需要在 Nginx 额外配置可信上游的真实 IP。

## 3. 配对

```bash
cat state/client.json
```

将以上两个字段合并到受控电脑 ~/.muxagent/config.json，保留其他配置。检查项目级配置和环境变量覆盖。使用同分支的 CLI 和手机端。若 daemon 已运行先执行 muxagent daemon stop，换服时执行 muxagent auth login --force 并扫码，随后执行 muxagent daemon start 和 muxagent daemon status。没有启用 Firebase 离线推送。

## 4. 运维

```bash
sudo docker compose logs --tail=80 relay db
sudo docker compose restart relay
```

保留私有 state/ 目录及其权限，只有 client.json 需要交给受控电脑。state/relay.env 含签名私钥，db.env 和 relay.json 含数据库凭据。不要分享 docker compose config 的输出。备份时同时保存 state/ 和数据库。以下命令把逻辑备份写入宿主机当前目录。

```bash
umask 077
sudo docker compose exec -T db sh -c 'PGPASSWORD="$RELAY_DB_PASSWORD" pg_dump -U muxrelay -Fc muxrelay' > "muxrelay-$(date +%Y%m%d-%H%M%S).dump"
```

升级前备份，将新版本包解压覆盖原部署文件，保留 state/，按第 1 节对应的包类型导入并启动。不要重新初始化或删除数据卷。普通停止可用 `sudo docker compose down`。默认 Compose 项目名 muxagent，避免与现有同名项目冲突。

## 从源码准备同样的文件

如果从 Git 签出源码，在有 Go 的 Linux 构建机上进入 relay 目录，执行下列命令后再进行首次安装。GitHub Actions 下载包可跳过这步。

```bash
CGO_ENABLED=0 go build -mod=readonly -trimpath -o deploy/muxagent-relay .
CGO_ENABLED=0 go build -mod=readonly -trimpath -o deploy/keygen ./scripts/generate_signing_pk
```
