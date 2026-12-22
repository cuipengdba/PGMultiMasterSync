# 发布包签名与校验

[English](en/VERIFY.md) · [验收清单](RELEASE.md)

v0.9.0 及之前的预览包只提供 SHA256SUMS。以下验签流程面向 v1.x 正式标签。主分支的开发包用于演练，不会被正式版验签脚本接受。

[开发演练](https://github.com/cuipengdba/PGMultiMasterSync/actions/runs/51100738688)为 [70c2220 的两个文件](https://github.com/cuipengdba/PGMultiMasterSync/attestations/85271990)生成签名证明。两份原件均通过，改动后的副本均被拒绝。独立验签也拒绝了错误提交和用正式版标签代替 main 的请求。

## 下载者

在 Linux amd64 上使用已登录的 GitHub CLI、Bash 和 GNU coreutils。将压缩包和 SHA256SUMS 放入同一空目录。先通过可信渠道核对标签及完整的 40 位提交号。使用已核对的源码检出中的脚本，在解压前执行以下命令。示例变量 `TAG` 与 `COMMIT` 来自发布记录，`SOURCE` 指向该检出。

```bash
bash "$SOURCE/scripts/verify-package.sh" "$TAG" "$COMMIT"
```

脚本对两个文件分别执行 [GitHub CLI 验签](https://cli.github.com/manual/gh_attestation_verify)，限制仓库、工作流、标签引用和提交号，并排除自托管运行器。随后核对清单只有预期的压缩包和摘要。任一环节失败就停止安装，保留原文件，检查工具版本、来源和网络连接。校验清单只用于核对字节完整性。

## 维护者

1. 核对[发布验收清单](RELEASE.md)和目标提交的 CI。在干净的 Linux amd64 检出使用相同 Go 版本执行 `make package`，将独立构建摘要与 CI 核对。
2. 在 GitHub Actions 手动启动 **Package provenance**。选中要发布的 v1.x.y 正式标签，传入已确认的 64 位小写 SHA-256。开发演练仅选 main 并使用 `1.x.y-dev`。
3. 工作流重新构建，核对版本、提交和摘要后，用[GitHub 构建证明](https://docs.github.com/en/actions/how-tos/secure-your-work/use-artifact-attestations/use-artifact-attestations)为两个文件生成签名。随后逐个验证原件，并检查修改后的副本均被拒绝。工作流无发布写权限。
4. 正式标签需在发布前从草稿下载复验，公开后再从公开链接下载复验，记录提交、工作流、包摘要及退出码。只有主分支演练记录时，不得据此声明正式版已验签。
