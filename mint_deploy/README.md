# Linux Mint 21.3 部署辅助文件

本目录随 CAPEv2 的 Mint 下游分支分发，配合仓库根目录的 `cape-config.sh` 使用。

- `deploy_cape_zh_cn.md`：完整部署手册（已脱敏；主机 IP、SSH 端口、用户名、样本哈希均用 `<...>` 占位）。
- `apply_cape_config.sh`：写 `custom/conf/kvm.conf` 与 `cape-web.env`，执行 Django migrate 并重启 CAPE 服务。
- `make_manifest.sh` / `stage_samples.sh` / `run_labeled_batch.sh` / `run_smoke_test.sh`：样本搬运、清单生成、批量提交与冒烟测试。

使用前把脚本中的 `/home/<user>` 替换为实际用户名。样本、样本清单和 SHA256 不要提交到本仓库；样本只在 `hostonly` 网络的 Windows guest 中运行，绝不在宿主机执行。
