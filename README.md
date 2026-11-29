# macOS 破解合集

我自己动手逆向 + 打补丁的 macOS 软件合集。每个项目都是**纯脚本、可复现、带回滚**——不依赖别人的破解包，改了什么、改成什么，全部写在文档里。

| 软件 | 版本 | 破解内容 | 状态 |
|---|---|---|---|
| [Alfred 6](alfred6/) | 6.0.3 (3225) | 15 处二进制补丁解锁 Powerpack 全部功能页 + 运行时注入汉化 | ✅ 完整 |
| [BetterDisplay](betterdisplay/) | 4.3.7 | 6 处补丁解锁 Pro（主程序 4 处 CLI 拦截 + Paddle 2 处授权） | ✅ 功能可用 |

---

## [Alfred 6](alfred6/)

Alfred 的 Powerpack 是三层串行校验，只破一层没用：`CheckASig` 授权链 → 每个功能页的 `isPowerpack` → Preferences 里的 `frSg == aRan && ppCk` 防篡改双判断。第三层的 `ppCk` 只在 RSA 验签成功的路径上赋值，伪造 license 过不去，必须直接改判定。

15 处补丁（framework 13 + Preferences 2）打完之后，再叠一层注入 dylib 做中文界面，449 条词表。

```bash
git clone https://github.com/2642086672/macos-crack.git
cd macos-crack/alfred6
./install.sh
```

支持 `--no-localize`（只破解不汉化）、`--status`、`--revert`。首次运行会把原始 App 备份到 `~/.alfred6/backup/`，之后每次从备份重建，幂等。

📖 [详细教程](alfred6/USAGE.md)

---

## [BetterDisplay](betterdisplay/)

BetterDisplay 的 Pro 解锁卡在一个反直觉的地方：作者用 [Paddle](https://paddle.com) 做授权，但真正的拦截点不在 Paddle 里，而在 App 自己处理 CLI 请求时的一条 feature 判定链上——4 个跳转全部指向同一段 `Pro required.` 错误构造代码。

把 4 处跳转全部 `nop` 掉，Pro 命令就能执行；再补掉 Paddle 的 `activated` 与 `verifyActivationDetails`，避免授权框架的 nil 崩溃。

```bash
cd macos-crack/betterdisplay
./install.sh      # 打补丁
./revert.sh       # 还原官方原版
```

验证过的 Pro 功能：`protectResolution`、`protectRefreshRate`、`protectHDR`、`saveFavoriteMode` / `favoriteMode`、`darkMode`、`inputSourceList`（返回真实 DDC 数据）、`gpuDithering`。

**已知限制**：CLI 的 `proAvailable` 仍返回 `off`。这个标志不受 Paddle 的 `activated` 控制（改 `activated`、手动触发 `productActivated` 回调、KVC 写属性三种方式都试过，全部无效），它是纯 Swift 属性，存在 class metadata 的 vtable 里，ObjC runtime 够不到。功能本身不受影响，但界面上「专业版」面板可能仍显示未激活。

📖 [详细说明](betterdisplay/README.md)

---

## 通用前提

- 所有脚本都假设软件装在 `/Applications`，且是**未修改过的官方版本**
- 改过的手动版本先重装官方包再跑脚本，否则备份进去的是坏样本
- 脚本会做 ad-hoc 重签，`spctl` 校验会变 rejected，但本地双击/`open` 正常运行
- 每个项目都把原始 App 备份在 `~/.<name>-crack/backup/`，`--revert` / `revert.sh` 随时还原

## 说明

这些是我自己机器上的学习记录，逆向过程、补丁位置、验证方法都写在各个 README 里。请支持正版——如果你长期使用某个软件，买一份授权。
