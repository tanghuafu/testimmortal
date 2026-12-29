# overlay —— 给上游打包层打补丁的地方

这个目录**不存放上游代码的拷贝**，只放你要改动的那几个文件，目录结构与上游
[ophub/amlogic-s9xxx-openwrt](https://github.com/ophub/amlogic-s9xxx-openwrt) 保持一致。

编译时 `scripts/patch-upstream-action.sh` 会把这里每个文件按相对路径覆盖到 runner
上的上游 action 副本（`_actions/ophub/amlogic-s9xxx-openwrt/<ref>/`），然后才调用上游
打包。所以：

- 目录为空 → 什么都不做，完全用上游最新打包逻辑（默认状态，推荐）
- 只放一个文件 → 只改那一处，其余仍跟随上游

## 用法示例

想固定某个机型的 FDT / 分区，就按上游路径放一份覆盖文件：

```
overlay/make-openwrt/openwrt-files/common-files/etc/model_database.conf
overlay/make-openwrt/openwrt-files/different-files/s905x3/rootfs/etc/modules.d/50-rtl8821cs
```

注意：

1. 路径必须在上游实际存在，否则脚本会 `::error::` 报“相对路径可能已变”并中断；
2. 这里是「整文件覆盖」，不是 diff。上游改了别的行，你的覆盖文件不会自动跟上，
   所以只放确实需要钉死的那几个文件；
3. 绝大多数定制其实不用 overlay —— 改 OpenWrt 源码用 `config/diy-part1.sh` /
   `config/diy-part2.sh`，装软件用 `config/plugins.conf` 就够了。
