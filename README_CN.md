# MonoDeck

[English](README.md) | **简体中文**

MonoDeck 是一款 macOS 原生应用，帮你在一个工作区内统一管理多个 Git 仓库，并按任务组织跨仓库的工作树。

比如，团队同时推进「到店自提」和「防止超卖」两个需求，都要改订单和库存服务。前者还涉及商城前端，后者还涉及支付服务。为每个需求建一个工作树分组，就能一眼看清各自涉及哪些仓库。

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
2. 右键点按 **repositories** 标题，选择**添加仓库**，输入 Git URL 或导入本地仓库。MonoDeck 会从远端克隆所选仓库。
3. 右键点按 **worktrees** 标题，选择**创建工作树分组**，填写分组名并选择仓库。分支默认与分组同名，有可用的同名本地分支时会复用。
4. 在侧栏选中工作树，查看**更改**和**提交**，在**终端**运行命令，或通过工具栏打开外部工具。

![MonoDeck 工作区概览](./.github/assets/worktree-changes.png)

## 更新分支

从指定的远端分支更新各工作树**当前检出的分支**。

| 操作 | `origin` 上的更新来源 | 仓库或成员的右键菜单示例 |
| --- | --- | --- |
| **从默认分支更新** | 远端默认分支 | **从 origin/main 更新** |
| **从远端同名分支更新** | 与当前分支同名的分支，不受上游配置影响 | **从 origin/feature-store-pickup 更新** |

![MonoDeck 分支更新菜单](./.github/assets/update-branches-menu.png)

### 更新范围

右键点按侧栏项目即可选择更新范围。顶部的**操作**菜单以当前选中项为准。

| 侧栏项目 | 更新范围 |
| --- | --- |
| 仓库或分组成员 | 仅该工作树 |
| 分组 | 该组的根工作树及全部成员 |
| **repositories** 标题 | 所有已登记仓库的主工作树 |
| **worktrees** 标题 | 所有分组的根工作树及成员，包括已折叠的分组 |

### 更新规则与风险

- 分支更新要求工作树干净、已检出本地分支，且没有进行中的 Git 操作。
- 优先快进合并，分支分叉时尝试变基。若双方没有共同祖先，或变基需要重放合并提交，则跳过该工作树。
- 变基前，对 `origin` 上的同名分支检查强制推送风险。只有确认该分支不存在，或更新来源已包含其最新提交时，才会变基。
- 变基冲突只会暂停受影响的工作树，其他工作树继续更新。请在发生冲突的工作树中手动解决冲突。
- 选择**操作 → 取消分支更新**后，MonoDeck 会跳过尚未开始的工作树。正在执行的快进或变基仍可能完成，已完成的更改不会回滚。

## 工作区如何组织

`repositories/` 存放各仓库的主工作树，`worktrees/` 按任务组织链接工作树。

```text
example-workspace/
├── .agents/skills/             # 共享技能
├── repositories/
│   ├── order-service/
│   └── storefront-web/
├── worktrees/
│   └── feature-checkout/       # 工作树分组
│       ├── order-service/
│       └── storefront-web/
└── AGENTS.md                   # 共享指令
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
- 创建成员工作树时，起点提交不能包含 Git 子模块。

### 工作区文件与自动提交

MonoDeck 可能自动提交整个 `.gitignore`（含手动修改）和内置的 `mono-deck-workflow` 技能。打开或重新加载工作区时，对内置技能的修改会被覆盖。自定义流程请另建技能。

---

[术语表](GLOSSARY.md) · [开发指南](DEVELOPMENT.md) · [更新日志](CHANGELOG.md)
