# QuestMobBang（Retail）

在正式服名称板上为“疑似当前任务怪”显示感叹号（API-only 方案）。

## 安装

1. 将 `QuestMobBang` 目录复制到 `_retail_/Interface/AddOns/`。
2. 进入游戏后确认插件已启用。

## 命令

- `/qmob on`：启用插件
- `/qmob off`：禁用插件
- `/qmob toggle`：切换启用状态
- `/qmob debug`：切换调试日志
- `/qmob size 24`：设置图标大小（10-64）
- `/qmob offset 18`：设置图标 Y 偏移（-20~60）
- `/qmob refresh`：手动刷新任务缓存和名称板

## 识别规则（API-only）

1. 角色当前存在未完成任务目标。
2. 单位是敌对可攻击且未死亡。
3. 满足其一：
   - `UnitIsQuestBoss(unit)` 为真；
   - 暴雪原生名称板任务图标可见。

## 说明

- 该方案不引入第三方任务数据库，稳定但覆盖率有限。
- 若后续需要更高识别率，可在此基础上追加“任务目标数据库匹配”模块。
