# `kboot-cli`：`kboot.dev.kcl` 拓扑清单、多进程热重载与内置 Round-Robin 代理

> **源码位置**：`packages/kboot-cli/kboot_cli.k`（L329–L2107）· `packages/kboot-cli/main.k`（L8–L68, L151–L199）  
> **端到端验证**：`make test-dev-server`（`tests/kpm_cluster/test_kboot_dev_e2e.sh`）

## 1. 声明式多服务开发拓扑：`kboot.dev.kcl`

无需手写复杂的 `docker-compose.yml` 或同时开 5 个终端窗口。在项目根目录放置 `kboot.dev.kcl`（由 `kboot_cli::parse_dev_config` 纯 K 解析），即可把多个微服务及其多副本端口、环境变量与前缀路由统一编排：

```kcl
# kboot.dev.kcl
service "ledger" {
    entry = "ledger_svc.k"
    port = 19100
    workers = 3               # 自动分配 19100 / 19101 / 19102 三个独立 OS 进程
    prefix = "/ledger"
    env = {
        DB_PATH = "/tmp/kpm_mesh.db"
    }
}

service "gateway" {
    entry = "gateway_svc.k"
    port = 19200
    workers = 2               # 自动分配 19200 / 19201 两个独立 OS 进程
    prefix = "/v1"
    env = {
        DB_PATH = "/tmp/kpm_mesh.db"
        UPSTREAM = "ledger"
    }
}
```

## 2. `kboot dev` 核心能力与完整命令选项

| 参数 / 子命令 | 说明 |
| :--- | :--- |
| `kboot dev --dir <dir>` | 启动项目（自动发现 `kboot.dev.kcl` 或回退单服务 `main.k`） |
| `--host` / `--port` / `--workers` (`--numprocs`) | 命令行覆盖绑定地址、起始端口（`1..65535`）与副本数（`1..256`） |
| `--proxy <port> --proxy-service <svc>` | 启动纯 K 内置 HTTP/1.1 Round-Robin 反向代理（支持严格 `Content-Length` 与 `Transfer-Encoding: chunked` 边界帧解析），自动向目标服务的全部副本均匀轮询转发 |
| `--logs` / `--no-watch` / `--once` | 流式聚合全部 Worker 日志 / 关闭文件监听 / 构建就绪后即退（CI 冒烟测试模式） |
| `kboot dev:status [--dir <d>] [--json]` | 查看全部托管进程 PID、端口、健康状态与重启次数 |
| `kboot dev:logs [--dir <d>] [target] [--tail N] [-f]` | 查看或实时追踪指定服务的日志输出 |
| `kboot dev:restart` / `kboot dev:stop` | 对单个服务或整个集群执行平滑重启或停止 |

## 3. 精准作用域热重载（Scoped Fingerprint + Atomic Binary Swap）

`kboot dev` 内部通过 `compute_scoped_fingerprints` + `build_services_parallel` 实现极速精准热重载：
1. **文件指纹监听**：递归计算 `.k` / `.kcl` 源码文件的 FNV-1a 指纹（自动忽略 `.git`、`build`、`.k-state`）。
2. **仅重编受影响服务**：若你只改动了 `gateway_svc.k`，只重编译 `gateway` 而不惊动正在运行的 3 个 `ledger` 副本！
3. **原子二进制替换（Atomic Swap）**：新二进制先编译到临时路径，成功后再原子重命名覆盖并触发 `kpm` 滚动重启；若编译有语法错误，**保留旧版本健康服务继续运行**并在终端即时报错。
4. **就绪探活横幅**：`wait_cluster_ready` 探测全部端口就绪后打印各服务地址与毫秒级耗时（`print_ready_banner`）。

```bash
# 本地启动 5 进程集群 + 19300 端口内置 Round-Robin 代理 + 实时聚合日志
./build/kboot dev --dir tests/kpm_cluster --proxy 19300 --proxy-service gateway --logs
```

- 上一篇：[kboot-cli · 7 个 make:* DDD 代码生成器](kboot-cli-generators.html)
- 教材配套：[第 9 章 · 微服务网格与 5 进程集群](../tutorial/ch09-mesh-cluster.html)
