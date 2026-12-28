# MonoDeck

[English](README.md) | **简体中文**

MonoDeck 是一款 macOS 原生应用，帮你按任务组织多个 Git 仓库的工作树。

![MonoDeck 工作区首页](./.github/assets/workspace-home.png)

## 下载安装

需要 Apple Silicon Mac 和 macOS 26.5 或更高版本。从 [Releases](../../releases) 下载 DMG，将 `MonoDeck.app` 拖入“应用程序”。

<details>
<summary>如果 macOS 阻止打开 MonoDeck</summary>

应用采用 ad hoc 签名，未经 Apple 公证。如果系统因隔离属性阻止打开，请先确认下载来源可信，再运行以下命令并重新打开应用。

```bash
xattr -dr com.apple.quarantine /Applications/MonoDeck.app
```

</details>

## 开始使用

1. 启动 MonoDeck，按提示安装 CLI 并选择**工作区**。首次使用可选空目录。
2. 点击**添加仓库**，输入 Git URL 或导入本地仓库。MonoDeck 会从远端克隆所选仓库。
3. 点击**创建工作树分组**，填写分组名并选择仓库。分支默认与分组同名，有可用的同名本地分支时会复用。
4. 在侧栏选中工作树，查看**更改**和**提交**，在**终端**运行命令，或通过工具栏打开外部工具。

![MonoDeck 工作区概览](./.github/assets/worktree-changes.png)

## 更新分支

Git 浏览器默认根据本地数据对比提交，并在侧栏用橙色 **↓** 标出落后于远端默认分支的仓库和工作树。选中仓库或工作树后，按 **⌘R** 可获取远端默认分支的最新提交并刷新对比结果。

| 侧栏操作 | 作用 |
| --- | --- |
| **同步主分支** | 将各仓库的同名本地分支快进到远端默认分支的最新提交。 |
| **跟进主分支** | 用远端默认分支更新当前分支。分叉时，仅在无需强制推送的情况下变基。 |
| **跟进远程分支** | 用远端同名分支更新当前分支。分叉时变基，远端无同名分支时跳过。 |

两种跟进操作都要求已检出本地分支、工作树干净，且没有进行中的 Git 操作。详见[更新规则](GLOSSARY.md#operations-and-boundaries)。

## 工作区如何组织

`repositories/` 存放各仓库的主工作树，`worktrees/` 按任务组织链接工作树。

```text
example-workspace/
├── .agents/skills/             # 共享技能
├── repositories/
│   ├── order-service/
│   └── storefront-web/
└── worktrees/
    └── feature-checkout/       # 工作树分组
        ├── order-service/
        └── storefront-web/
```

在设置中导出或导入 YAML，即可分享工作区配置。

## CLI 与 Agent

在工作区根目录运行命令，或启动 Agent 并让它用 `$mono-deck-workflow` 创建分组。

```bash
mono-deck workspace tree
mono-deck group create feature-refunds --repo order-service --repo storefront-web
```

## 使用须知

- 删除工作树或分组会永久移除相关工作树及其当前本地分支。未提交的改动会丢失，未合并的提交也可能丢失。
- 删除仓库时，MonoDeck 会先移除该仓库在各分组中的工作树及其当前本地分支，再将本地克隆移至废纸篓。
- 取消或失败后请检查结果，已完成的改动可能保留。
- 关闭窗格、切换工作区或删除工作目录会关闭相关终端。退出或重启 MonoDeck 会关闭所有内置终端。
- 创建成员工作树时，起点提交不能包含 Git 子模块。

### 工作区文件与自动提交

MonoDeck 可能自动提交整个 `.gitignore`（含手动修改）和内置的 `mono-deck-workflow` 技能。打开或重新加载工作区时，对内置技能的修改会被覆盖。自定义流程请另建技能。

[术语表](GLOSSARY.md) · [开发指南](DEVELOPMENT.md) · [更新日志](CHANGELOG.md)
