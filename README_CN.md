# MonoDeck

[English](README.md) | **简体中文**

MonoDeck 是一款 macOS 原生应用，帮助开发者在同一工作区管理多个仓库、组织跨仓库任务，并打造业务专属 AI 工作流。

## 下载安装

MonoDeck 需要搭载 Apple Silicon 芯片且运行 macOS 26.5 或更高版本的 Mac。在 GitHub 仓库首页打开 [Releases](../../releases)，下载 DMG，将 `MonoDeck.app` 拖入“应用程序”。

DMG 内的 `MonoDeck.app` 采用 ad hoc 签名，未经过 Apple 公证。若下载隔离标记阻止 App 打开，确认安装包来源可信后，可运行以下命令再打开 App。

```bash
xattr -dr com.apple.quarantine /Applications/MonoDeck.app
```

## 主要功能

- 批量添加和更新仓库，创建、编辑和清理工作树分组。
- 查看当前工作目录的本地更改、独有提交和落后提交。终端标签会自动打开 shell，工具栏可以打开外部工具。
- 支持 Agent 通过 `mono-deck` CLI 和 `mono-deck-workflow` SKILL 管理仓库与分组。

## 工作区如何组织

工作区包含共享文件、成员仓库和任务工作树分组。每个分组汇集当前任务所需仓库工作树。

```text
example-workspace/               # 工作区
├── .agents/
│   └── skills/                  # 共享技能
├── docs/                        # 共享项目文档
├── repositories/
│   ├── order-service/           # 成员仓库
│   └── storefront-web/          # 成员仓库
├── worktrees/
│   └── feature-checkout/        # 任务工作树分组
│       ├── order-service/       # 任务成员工作树
│       └── storefront-web/      # 任务成员工作树
└── AGENTS.md                    # 工作区 Agent 协作说明
```

工作区根目录是工作区仓库的主工作树，用于存放共享的提示词、技能和项目文档。各分组的根目录是该仓库的链接工作树。每个成员仓库在 `repositories/` 下有自己的主工作树，它在各分组中的任务成员工作树则是同一个成员仓库的链接工作树。

![MonoDeck 工作区中的任务工作树分组、本地更改和独有提交](./.github/assets/1-workspace-overview.png)

## 开始使用

1. 启动 MonoDeck，按引导安装 CLI 并选择工作区目录。首次使用可选一个专用的空目录。
2. 通过 URL 添加仓库，或在添加窗口的“导入”菜单中扫描本地仓库。添加仓库使用本机 Git 认证从远端克隆。
3. 选择**创建工作树分组**，并选中当前任务所需的仓库。分组名须是符合 Git 分支命名规则的单层目录名，例如 `feature-checkout`。初始分支名默认与分组同名，也可填写 `feature/checkout`。创建分组使用本地 Git 引用，有可用的同名本地分支时会复用。后续新增成员沿用相同的初始分支名和分支选择规则。

   ![创建工作树分组的窗口，已填写分组名和初始分支名，并选中两个仓库](./.github/assets/2-create-worktree-group.png)

4. 选中分组或单个成员，通过工具栏在已安装的 Agent、编辑器、终端或 Git 工具中打开。
5. 在**更改**中查看本地改动的文件，在**提交**中查看当前工作目录的独有提交。两个标签分别显示文件数和提交数。分支摘要显示落后的提交数。两项提交统计均以本地记录的远端默认分支为基准。

   在同一工作目录内切换标签时，两个列表会分别保留浏览位置。在任一标签中都可以按 `⌘R` 刷新 Git 详情。

   切到**终端**标签，在当前工作目录启动 shell 或恢复已有会话。切换标签或选择同一工作区的其他目录时，会话继续运行。运行 `exit` 可结束会话。点击**打开终端**或再次进入该标签，都能启动新的 shell。

   切换工作区或删除工作目录时，应用会在确认后结束受影响的会话。退出 MonoDeck 时，空闲 shell 会自动关闭，仍有运行中或暂停的任务时会请求确认。重新打开应用会恢复该工作区上次选中的标签。如果是**终端**，应用会启动新的 shell。

6. 在侧栏选择要执行的更新操作。

   | 操作 | 提交来源 | 更新目标 | 策略 |
   | --- | --- | --- | --- |
   | `repositories` · **同步主分支** | 远程主分支 | 与主分支同名的本地分支 | 仅快进。 |
   | `worktrees` · **跟进主分支** | 远程主分支 | 当前检出的分支 | 优先快进。分叉时，仅在变基后无需强制推送的情况下变基。 |
   | `worktrees` · **跟进远程分支** | 远程同名分支 | 当前检出的分支 | 优先快进，分叉时变基。远端没有同名分支时跳过。 |

   两个跟进操作都要求工作树干净、已检出本地分支且没有进行中的 Git 操作。遇到变基冲突时，可在结果中标出的工作树内解决冲突并继续变基，或中止变基。更多细节见[分支更新规则](GLOSSARY.md#operations-and-boundaries)。

   ![按分组显示已更新和已跳过项目的工作树更新结果](./.github/assets/3-worktree-update-results.png)

## CLI 与 Agent

按引导安装 CLI 后，可在工作区根目录运行 `mono-deck` 命令。

```bash
# 查看工作区结构
mono-deck workspace tree
# 创建工作树分组
mono-deck group create '<group>' --repo '<repo1>' --repo '<repo2>'
```

安装内置工作流技能后，从工作区根目录启动 Agent。Agent 可根据任务自动调用 `mono-deck-workflow` 来管理仓库和工作树分组，你也可以在提示中用 `$mono-deck-workflow` 显式调用。

比如当用户和 Agent 讨论完需求、准备开始开发时，可以对它说「帮我创建一个工作树分组」。Agent 会根据对话建议分组名、初始分支和要纳入的仓库，用户确认后，Agent 会运行 mono-deck 命令完成相关资源的创建。创建成功后，分组会显示在 MonoDeck 中。

### 工作区文件与自动提交

MonoDeck 维护以下工作区文件，并按需自动提交到工作区仓库。

- **`.gitignore`** 会按需补充忽略规则，主要是为了在工作区仓库中忽略成员仓库。自动提交包含整个文件，可能一并提交你的手动修改。
- **`mono-deck-workflow`** SKILL 会在打开或重新加载工作区时同步，如有本地改动会被丢弃，如果需要自定义流程可另建 `.agents/skills/mono-deck-workflow-addon/SKILL.md`。

## 使用须知

- **分享配置**可在设置中将工作区配置导出为 YAML 文件，再在目标工作区导入。导入会添加缺失的仓库和分组。匹配与冲突规则见[工作区配置导入说明](GLOSSARY.md#operations-and-boundaries)。
- **在 `worktrees` 区域删除工作树或分组**会永久移除对应工作树及其当前本地分支。未提交改动随工作树移除，未合并提交可能丢失。删除仓库会先移除该仓库在各分组中的受管工作树及其当前本地分支，再将其本地克隆目录移至废纸篓。已锁定的工作树需先用 Git 解锁。确认前请核对范围和需要保留的内容。

  ![工作树删除预览，显示工作树路径和有未提交改动的状态](./.github/assets/4-delete-member-worktree.png)

- **取消或部分失败**可能保留已完成的效果，请按结果列表核对已完成和待处理的项目。
- 创建任务成员工作树时，起点提交不能包含 **Git 子模块**。

## 开发与发布

构建、测试和发布流程见[开发指南](DEVELOPMENT.md)，版本变更见[更新日志](CHANGELOG.md)。
