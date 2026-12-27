# X 源（x-source）

把 X 列表 <https://x.com/i/lists/1900202714682056769> 里的视频做成红果 tvOS 的一个站源：
grok bot 定期抓取列表 → 写入 inbox JSON → 构建脚本剔除 AI 短剧、生成 `x.m3u8` →
提交进本仓库 → App 的 Go 核心按 URL 拉取 M3U8，把每条视频当成一部「单集短剧」进剧场。

```
grok bot ──写──▶ x-source/inbox/*.json ──build_x_source.py──▶ x-source/x.m3u8 ──git push──▶ raw.githubusercontent.com
                                                                        │
红果 tvOS Go 核心（provider_xlist）◀──拉取 M3U8（jsDelivr 兜底）────────┘
```

## 1. Grok bot 产出约定

列表需要登录才能看，外部 fetch 抓不到，由 grok bot 抓取后写 JSON。
bot 把文件写到 `x-source/inbox/`（文件名随意，建议 `inbox/<日期>.json`；
也可以直接覆盖同一个文件，构建脚本按 tweetId 去重）。

单个文件是一个对象或纯数组，`items` 每条视频：

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `tweetId` | ✅ | 推文 ID（字符串），去重键 |
| `videoUrl` | ✅ | 视频直链（video.twimg.com 的 mp4） |
| `kind` | 建议 | `live` = 真人拍摄；`ai` = AI 短剧（构建时剔除）。缺省按「保留」处理并告警 |
| `tweetUrl` | | 推文链接，缺省由 tweetId 拼 |
| `author` | | 作者 handle（不含 @） |
| `authorName` | | 作者显示名 |
| `title` | | 视频标题；缺省取推文文案首行，再缺省用「@作者 的视频」 |
| `poster` | | 封面图 URL（pbs.twimg.com） |
| `text` | | 推文文案 |
| `durationSec` | | 时长（秒），写进 #EXTINF |
| `kindNote` | | 可选：AI/真人的判定依据，方便人工复核 |

文件级字段：`listId`（列表 ID，校验用）、`fetchedAt`（ISO 时间，决定去重时谁覆盖谁）。

示例见 `samples/sample-list.json`（首次跑通用，里面是占位数据；bot 接入后以 inbox 为准）。

**AI / 真人的判定由 bot 在抓取时完成**（bot 能看视频内容）：AI 生成的短剧画面、
配音、剧集式叙事 → `ai`；真人出镜或实拍画面 → `live`。拿不准的给 `live` 并写 `kindNote`。

## 2. 构建

```sh
python3 x-source/build_x_source.py            # inbox → x.m3u8，打印摘要
python3 x-source/build_x_source.py --commit   # 构建后 git add/commit/push x.m3u8
python3 x-source/build_x_source.py --samples  # 没有 inbox 数据时，用 samples/ 先出一份
```

规则：

- 按 `tweetId` 去重，`fetchedAt`（或文件 mtime）新的覆盖旧的；
- `kind == "ai"` 剔除；`kind` 缺失保留并告警（`--drop-unknown` 可改成剔除）；
- 顺序沿用 bot 给的顺序（即列表顺序）；
- 输出 `x-source/x.m3u8`，头部带列表 ID、更新时间、条数；
- 与现有 x.m3u8 相比**只有 `#EXT-X-UPDATED` 时间戳不同**时视为无变化：不落盘、不提交
  （定时任务因此不会产生空提交）。

## 3. M3U8 格式（App 端 provider_xlist 解析）

```
#EXTM3U
#EXT-X-LIST:1900202714682056769
#EXT-X-UPDATED:2026-12-27T19:00:00+09:00
#EXT-X-COUNT:3
#EXT-X-SOURCE:https://x.com/i/lists/1900202714682056769
#EXTINF:42.5,视频标题 | @作者
#EXT-X-VIDEO-ID:1234567890123456789
#EXT-X-AUTHOR:作者handle
#EXT-X-AUTHOR-NAME:作者显示名
#EXT-X-POSTER:https://pbs.twimg.com/media/xxx.jpg
#EXT-X-TWEET:https://x.com/i/status/1234567890123456789
#EXT-X-TEXT:推文文案（单行）
https://video.twimg.com/ext_tw_video/.../xxx.mp4
```

每条视频 = 一个 `#EXTINF` 块 + 一行视频 URL。mpv 本身不读这个文件
（Go 核心解析后逐条取 mp4 播放），自定义 `#EXT-X-*` 标签只是元数据。

## 4. App 里的「X」站源

- Go 核心新增站源 `xlist`（`fork/core/provider_xlist.go` + 三个补丁，见 fork/ 说明）：
  目录 = M3U8 每条视频一部单集剧（海报、标题、作者），详情 = 单集，播放 = mp4 直链；
  搜索按标题/作者/文案本地过滤；两个构建（火龙果短剧 / 真果鉴）都包含 X 源。
- M3U8 拉取地址（按顺序尝试）：
  1. `https://raw.githubusercontent.com/liguanglai/guoapp-tvos/main/x-source/x.m3u8`
  2. `https://cdn.jsdelivr.net/gh/liguanglai/guoapp-tvos@main/x-source/x.m3u8`
- 剧场站源选择器里叫「X 源」，描述「X 列表 · 真人视频」。
- 核心目录缓存 15 分钟：push 新 M3U8 后最多 15 分钟在 App 里生效。
- 仓库 2026-12-27 改为**公开**：私有仓时 raw.githubusercontent 与 jsDelivr 都 404，
  App 端无 GitHub 令牌拉不到文件；公开后两条通道都通（GitHub Pages 需要 Pro 计划，
  Cloudflare 令牌没有 Pages 权限，故选最省事的公开仓库）。

## 5. 定期更新

定时任务（会话 schedule「X 源定时更新 M3U8」，每 3 小时）：跑
`build_x_source.py --commit`；inbox 有实质变化才 commit + push，无变化或 inbox 为空
直接跳过。bot 抓取频率由 bot 自己定；App 侧靠 15 分钟目录缓存兜底。
